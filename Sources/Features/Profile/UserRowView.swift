//
//  UserRowView.swift
//  Tweet
//
//  Created by Tomás Hongo on 2025/6/10.
//
import SwiftUI
import Combine
import OSLog

private let userRowLogger = Logger(subsystem: "com.zz", category: "UserRowView")

actor UserRowLoadGate {
    static let shared = UserRowLoadGate(limit: Constants.USER_VISIBLE_BATCH_SIZE)

    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, Error>
    }

    private let limit: Int
    private var activeCount = 0
    private var waiters: [Waiter] = []

    init(limit: Int) {
        self.limit = max(1, limit)
    }

    func withPermit<T>(_ operation: @Sendable () async throws -> T) async throws -> T {
        try await acquire()
        defer { release() }
        try Task.checkCancellation()
        return try await operation()
    }

    /// Runs `operation` on a permit already taken with `acquire()`, then gives it back.
    func withAcquiredPermit<T>(_ operation: @Sendable () async throws -> T) async throws -> T {
        defer { release() }
        return try await operation()
    }

    func acquire() async throws {
        try Task.checkCancellation()
        if activeCount < limit {
            activeCount += 1
            return
        }

        let waiterId = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                waiters.append(Waiter(id: waiterId, continuation: continuation))
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: waiterId) }
        }

        if Task.isCancelled {
            release()
            throw CancellationError()
        }
    }

    private func cancelWaiter(id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = waiters.remove(at: index)
        waiter.continuation.resume(throwing: CancellationError())
    }

    private func release() {
        if waiters.isEmpty {
            activeCount = max(0, activeCount - 1)
        } else {
            waiters.removeFirst().continuation.resume()
        }
    }
}

/// A row's user lookup took longer than `UserRowView.loadTimeout`.
private struct UserRowLoadTimeout: Error {}

@available(iOS 16.0, *)
struct UserRowView: View {
    let userId: String
    let cancellationToken: UUID
    let onShowLogin: (() -> Void)?
    let onTap: ((User) -> Void)?
    let onLoadFailed: ((String) -> Void)?
    let onPermanentlyBlacklisted: ((String, TimeInterval) -> Void)?
    @ObservedObject private var user: User
    @State private var isFollowing: Bool = false
    @State private var showFullProfile: Bool = false
    @State private var isLoading: Bool = true
    @State private var loadFailed: Bool = false
    @State private var loadingTask: Task<Void, Never>?
    @State private var currentCancellationToken: UUID
    @State private var isToggling: Bool = false
    @EnvironmentObject private var hproseInstance: HproseInstance
    private let horizontalRowPadding: CGFloat = 8
    private static let loadTimeout: Duration = .seconds(15)
    
    // MARK: - Initialization
    init(
        userId: String,
        cancellationToken: UUID,
        onShowLogin: (() -> Void)? = nil,
        onTap: ((User) -> Void)? = nil,
        onLoadFailed: ((String) -> Void)? = nil,
        onPermanentlyBlacklisted: ((String, TimeInterval) -> Void)? = nil
    ) {
        self.userId = userId
        self.cancellationToken = cancellationToken
        self.onShowLogin = onShowLogin
        self.onTap = onTap
        self.onLoadFailed = onLoadFailed
        self.onPermanentlyBlacklisted = onPermanentlyBlacklisted
        self._currentCancellationToken = State(initialValue: cancellationToken)
        // Initialize ObservedObject with singleton instance
        self._user = ObservedObject(wrappedValue: User.getInstance(mid: userId))
    }
    
    private func formatRegistrationDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.setLocalizedDateFormatFromTemplate("yMMMM")
        return String(format: NSLocalizedString("Since %@", comment: ""), formatter.string(from: date))
    }

    private var hasRenderableUser: Bool {
        user.hasValidUsername
    }

    private var displayName: String {
        user.name?.realUserLabel ??
        user.username?.realUserLabel ??
        userId
    }

    private var usernameText: String? {
        guard let username = user.username?.realUserLabel else {
            return nil
        }
        return "@\(username)"
    }

    private var identityText: Text {
        var text = Text(displayName)
            .font(.subheadline)
            .fontWeight(.semibold)

        if let usernameText {
            text = text + Text(" \(usernameText)")
                .font(.subheadline)
                .foregroundColor(.gray)
        }

        return text
    }
    
    var body: some View {
        VStack(spacing: 0) {
            if !loadFailed {
                if isLoading && !hasRenderableUser {
                    loadingPlaceholderRow
                } else {
                    HStack(alignment: .top, spacing: 4) {
                        Avatar(user: user, size: 48)

                        VStack(alignment: .leading, spacing: 4) {
                            HStack(alignment: .top, spacing: 8) {
                                VStack(alignment: .leading, spacing: 4) {
                                    identityText
                                        .fixedSize(horizontal: false, vertical: true)
                                    if hasRenderableUser {
                                        Text(formatRegistrationDate(user.timestamp))
                                            .font(.caption)
                                            .foregroundColor(.gray)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)

                                if userId != hproseInstance.appUser.mid {
                                    DebounceButton(
                                        cooldownDuration: 0.5,
                                        enableHaptic: false
                                    ) {
                                        guard !hproseInstance.appUser.isGuest else {
                                            onShowLogin?()
                                            return
                                        }
                                        guard !isToggling else { return }
                                        isToggling = true
                                        let wanted = !isFollowing
                                        isFollowing = wanted
                                        Task {
                                            await handleToggleFollowing(for: user, wanted: wanted)
                                            await MainActor.run { isToggling = false }
                                        }
                                    } label: {
                                        Text(isFollowing ? NSLocalizedString("Unfollow", comment: "Unfollow button") : NSLocalizedString("Follow", comment: "Follow button"))
                                            .font(.subheadline)
                                            .fontWeight(.medium)
                                            .padding(.horizontal, 16)
                                            .padding(.vertical, 8)
                                            .background(
                                                RoundedRectangle(cornerRadius: 20)
                                                    .stroke(isFollowing ? Color.red : XTheme.accentColor, lineWidth: 1)
                                            )
                                            .foregroundColor(isFollowing ? .red : XTheme.accentColor)
                                    }
                                    .disabled(isToggling)
                                    .opacity(isToggling ? 0.6 : 1.0)
                                }
                            }

                            if let profile = user.profile, !profile.isEmpty {
                                Group {
                                    if showFullProfile {
                                        Text(profile)
                                            .font(.body)
                                            .foregroundColor(.primary)
                                            .lineLimit(nil)
                                        Button(NSLocalizedString("Show less", comment: "Show less button")) {
                                            showFullProfile = false
                                        }
                                        .font(.caption)
                                        .foregroundColor(.themeAccent)
                                        .buttonStyle(.plain)
                                    } else {
                                        Text(profile)
                                            .font(.body)
                                            .foregroundColor(.primary)
                                            .lineLimit(3)
                                            .truncationMode(.tail)
                                        if profile.count > 200 {
                                            Button(NSLocalizedString("...", comment: "More options button")) {
                                                showFullProfile = true
                                            }
                                            .font(.caption)
                                            .foregroundColor(.themeAccent)
                                            .buttonStyle(.plain)
                                        }
                                    }
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.horizontal, horizontalRowPadding)
                    .padding(.vertical, 8)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        if hasRenderableUser { onTap?(user) }
                    }
                }

                Divider()
                    .padding(.horizontal, horizontalRowPadding)
            }
        }
        .onAppear {
            loadUser()
        }
        .onDisappear {
            // Cancel any ongoing loading task when view disappears
            loadingTask?.cancel()
        }
        .onReceive(hproseInstance.appUser.$followingList) { newList in
            // Keep button state in sync with appUser's followingList — needed when
            // returning from a profile screen where the follow state may have changed,
            // and to backfill the initial value once followingList finishes loading.
            isFollowing = newList?.contains(userId) ?? false
        }
        .onChange(of: cancellationToken) { _, newToken in
            // Cancel loading task when cancellation token changes
            if newToken != currentCancellationToken {
                loadingTask?.cancel()
                currentCancellationToken = newToken
            }
        }
    }
    
    private func handleToggleFollowing(for user: User, wanted: Bool) async {
        let ret = await FollowAction.setFollowing(user, to: wanted)
        await MainActor.run {
            isFollowing = ret ?? !wanted
            // An unresolvable user's row was kept only so it could be unfollowed.
            if ret == false, !hasRenderableUser {
                onLoadFailed?(userId)
            }
        }
    }
    
    private func loadUser() {
        // Cancel any existing loading task
        loadingTask?.cancel()
        
        // Store the current cancellation token for this task
        let taskCancellationToken = currentCancellationToken
        
        // Create a new loading task
        loadingTask = Task {
            do {
                // Check if this task should be cancelled before starting
                guard taskCancellationToken == currentCancellationToken else {
                    userRowLogger.debug("User load cancelled before start: \(userId, privacy: .private(mask: .hash))")
                    return
                }

                let cachedUser = await TweetCacheManager.shared.fetchUser(mid: userId)
                if hasRenderableIdentity(cachedUser) {
                    await MainActor.run {
                        guard !Task.isCancelled && taskCancellationToken == currentCancellationToken else { return }
                        self.isFollowing = (hproseInstance.appUser.followingList)?.contains(userId) ?? false
                        self.isLoading = false
                    }

                    _ = await hproseInstance.applyReadNodeBaseUrlIfAvailable(for: cachedUser, reason: "user row cached route")
                    guard !Task.isCancelled && taskCancellationToken == currentCancellationToken else { return }

                    do {
                        _ = try await UserRowLoadGate.shared.withPermit {
                            guard !Task.isCancelled else {
                                throw CancellationError()
                            }
                            userRowLogger.debug("Refreshing expired cached user if needed: \(userId, privacy: .private(mask: .hash))")
                            return try await hproseInstance.fetchUser(userId)
                        }
                    } catch is CancellationError {
                        userRowLogger.debug("Cached user refresh cancelled: \(userId, privacy: .private(mask: .hash))")
                    } catch {
                        userRowLogger.warning("Cached user refresh failed; retaining row for \(userId, privacy: .public): \(error.localizedDescription, privacy: .public)")
                    }
                    return
                }
                
                // As on Android: the row gives up after 15s, but only the lookup counts a
                // failure. The 15s start once the row holds a load slot, so time spent queued
                // behind other users' lookups never makes this user look failed. The slot is
                // held only while the row waits: a lookup that outlives its row (to finish and
                // count its own failure) must not hold a slot, or a few lookups hung on an
                // unresponsive server stall every other row behind them.
                try await UserRowLoadGate.shared.acquire()
                let lookup = Task {
                    userRowLogger.info("Loading uncached user: \(userId, privacy: .public)")
                    return try await hproseInstance.fetchUser(userId, refreshExpiredCacheInBackground: false)
                }
                let fetchedUser = try await UserRowLoadGate.shared.withAcquiredPermit {
                    try await Self.result(of: lookup, within: Self.loadTimeout)
                }
                
                // Check if task should be cancelled before processing
                guard taskCancellationToken == currentCancellationToken else {
                    userRowLogger.debug("User load cancelled during processing: \(userId, privacy: .private(mask: .hash))")
                    return
                }
                
                // The user singleton will be automatically updated by fetchUser's background task
                // @ObservedObject will cause view to refresh when singleton's @Published properties change
                // Only remove the row when fetchUser gives us no usable user object.
                // A successful load must include a real name or username.
                if let fetchedUser = fetchedUser, hasRenderableIdentity(fetchedUser) {
                    // Valid user loaded - hide spinner and show user
                    userRowLogger.info("Loaded user row: \(fetchedUser.mid, privacy: .public)")
                    await MainActor.run {
                        // Check if task was cancelled before updating UI
                        guard !Task.isCancelled && taskCancellationToken == currentCancellationToken else { return }
                        self.isFollowing = (hproseInstance.appUser.followingList)?.contains(userId) ?? false
                        self.isLoading = false
                    }
                } else {
                    await hideAndBlacklistUser(
                        taskCancellationToken: taskCancellationToken,
                        reason: "fetchUser returned no usable user object"
                    )
                }
            } catch is CancellationError {
                userRowLogger.debug("User load cancelled: \(userId, privacy: .private(mask: .hash))")
            } catch is UserRowLoadTimeout {
                userRowLogger.warning("User load timed out for \(userId, privacy: .public)")
                await hideAndBlacklistUser(
                    taskCancellationToken: taskCancellationToken,
                    reason: "not resolved within 15s"
                )
            } catch {
                userRowLogger.error("User load failed after retries for \(userId, privacy: .public): \(error.localizedDescription, privacy: .public)")
                await hideAndBlacklistUser(
                    taskCancellationToken: taskCancellationToken,
                    reason: "fetchUser threw after retries"
                )
            }
        }
    }

    /// Waits up to `timeout` for `lookup`, then stops waiting and leaves it running (throws
    /// `UserRowLoadTimeout`). Cancelling the caller while it waits cancels the lookup.
    private static func result(of lookup: Task<User?, Error>, within timeout: Duration) async throws -> User? {
        let (outcomes, outcome) = AsyncStream.makeStream(of: Result<User?, Error>?.self)
        let waiter = Task { outcome.yield(await lookup.result) }
        let timer = Task {
            try? await Task.sleep(for: timeout)
            outcome.yield(nil)
        }
        defer {
            waiter.cancel()
            timer.cancel()
            outcome.finish()
        }
        let first = await withTaskCancellationHandler {
            var iterator = outcomes.makeAsyncIterator()
            return await iterator.next()
        } onCancel: {
            lookup.cancel()
        }
        try Task.checkCancellation()
        switch first {
        case .some(.some(let result)):
            return try result.get()
        case .some(.none):
            throw UserRowLoadTimeout()
        case .none:
            throw CancellationError()
        }
    }

    private func hasRenderableIdentity(_ candidate: User?) -> Bool {
        guard let candidate else { return false }
        return candidate.hasValidUsername
    }

    private func hideAndBlacklistUser(taskCancellationToken: UUID, reason: String) async {
        await MainActor.run {
            guard !Task.isCancelled && taskCancellationToken == currentCancellationToken else { return }
            self.isLoading = false
            if hproseInstance.appUser.followingList?.contains(userId) == true {
                self.isFollowing = true
                return
            }
            userRowLogger.error("Dismissing user row \(userId, privacy: .public): \(reason, privacy: .public)")
            // Blocked for the session, not counted: the user lookup counts its own failure.
            BlackList.shared.blockForSession(userId)
            let permanentFailureStartedAt = BlackList.shared.permanentFailureStartedAt(userId)
            self.loadFailed = true
            self.onLoadFailed?(userId)
            if let permanentFailureStartedAt {
                self.onPermanentlyBlacklisted?(userId, permanentFailureStartedAt)
            }
        }
    }

    private var loadingPlaceholderRow: some View {
        HStack(alignment: .top, spacing: 8) {
            ZStack {
                Circle()
                    .fill(Color.gray.opacity(0.18))
                ProgressView()
                    .scaleEffect(0.7)
            }
            .frame(width: 48, height: 48)

            VStack(alignment: .leading, spacing: 8) {
                RoundedRectangle(cornerRadius: 4)
                    .fill(Color.gray.opacity(0.18))
                    .frame(width: 132, height: 14)
                RoundedRectangle(cornerRadius: 4)
                    .fill(Color.gray.opacity(0.12))
                    .frame(width: 88, height: 12)
            }
            .padding(.top, 3)

            Spacer()
        }
        .padding(.horizontal, horizontalRowPadding)
        .padding(.vertical, 8)
    }
}

private extension String {
    var realUserLabel: String? {
        let label = trimmingCharacters(in: .whitespacesAndNewlines)
        guard !label.isEmpty,
              label.range(of: "loading", options: [.caseInsensitive, .anchored]) == nil else {
            return nil
        }
        return label
    }
}

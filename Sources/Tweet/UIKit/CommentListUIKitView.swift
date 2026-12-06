//
//  CommentListUIKitView.swift
//  Tweet
//
//  One scrolling table for TweetDetailView: a persistent SwiftUI tweet header
//  and reusable UIKit comment cells.
//

import SwiftUI
import UIKit

@available(iOS 16.0, *)
struct CommentListUIKitView<Header: View>: View {
    let header: Header
    @Binding var comments: [Tweet]
    let parentTweet: Tweet
    let commentFetcher: @Sendable (UInt, UInt) async throws -> [Tweet?]
    let notifications: [CommentListNotification]
    var hasUserScrolled: Binding<Bool> = .constant(true)
    /// Bound to the parent's pull-to-refresh flag. A refresh rewrites `comments`
    /// from the parent, which makes the table re-display its last row and fire
    /// `onReachBottom`; without this gate that starts a load-more against a page
    /// cursor the refresh has already invalidated.
    var isRefreshing: Binding<Bool> = .constant(false)
    /// True while the parent's first server read of its comments is still pending, so an
    /// empty list is worth waiting for. Owned by the parent, which runs that read; when it
    /// finishes (with comments, none, or a failure) the loading row goes away.
    var isLoading: Bool = false
    let commentsVideoCoordinator: CommentsVideoPlaybackCoordinator
    let onAvatarTap: (User) -> Void
    let onShowLogin: () -> Void
    let onShowToast: (String, Bool) -> Void

    @EnvironmentObject private var hproseInstance: HproseInstance
    @State private var isLoadingMore = false
    @State private var hasMoreComments = true
    @State private var currentPage: UInt = 0
    @State private var initialLoadComplete = false
    @State private var showNoMoreComments = false
    @State private var loadedParentTweetId: String?

    private let pageSize: UInt = 10
    private let minimumLoadingDuration: TimeInterval = 0.5

    var body: some View {
        CommentListTableRepresentable(
            header: AnyView(header
                .overlay(alignment: .bottom) {
                    if !comments.isEmpty {
                        Rectangle()
                            .fill(Color(uiColor: XTheme.border).opacity(0.7))
                            .frame(height: 1)
                    }
                }
                .environmentObject(hproseInstance)
                .environmentObject(ThemeManager.shared)
                .desktopButtonStyle()),
            comments: comments,
            parentTweet: parentTweet,
            hproseInstance: hproseInstance,
            commentsVideoCoordinator: commentsVideoCoordinator,
            commentCount: parentTweet.commentCount ?? 0,
            isLoading: isLoading,
            isLoadingMore: isLoadingMore,
            showNoMoreComments: showNoMoreComments,
            onReachBottom: { handleReachBottom() },
            onAvatarTap: onAvatarTap,
            onShowLogin: onShowLogin,
            onShowToast: onShowToast,
            onCommentTap: { comment in
                NotificationCenter.default.post(
                    name: NSNotification.Name("NavigateToCommentDetail"),
                    object: nil,
                    userInfo: ["comment": comment, "parentTweet": parentTweet]
                )
            }
        )
        .task(id: parentTweet.mid) {
            guard loadedParentTweetId != parentTweet.mid else { return }
            loadedParentTweetId = parentTweet.mid
            // TweetDetailView owns the independent server comments read. This view
            // only reflects the bound cache/server results and handles pagination.
            initialLoadComplete = true
            if !comments.isEmpty {
                currentPage = UInt((comments.count - 1) / Int(pageSize))
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .newCommentAdded)) { notif in
            if let comment = notif.userInfo?["comment"] as? Tweet,
               let parentTweetId = notif.userInfo?["parentTweetId"] as? String,
               let notification = notifications.first(where: { $0.name == .newCommentAdded }),
               notification.shouldAccept(comment) {
                notification.action(comment, parentTweetId)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .commentDeleted)) { notif in
            if let comment = notif.userInfo?["comment"] as? Tweet,
               let parentTweetId = notif.userInfo?["parentTweetId"] as? String,
               let notification = notifications.first(where: { $0.name == .commentDeleted }),
               notification.shouldAccept(comment) {
                notification.action(comment, parentTweetId)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .commentRestored)) { notif in
            if let comment = notif.userInfo?["comment"] as? Tweet,
               let parentTweetId = notif.userInfo?["parentTweetId"] as? String,
               let notification = notifications.first(where: { $0.name == .commentRestored }),
               notification.shouldAccept(comment) {
                notification.action(comment, parentTweetId)
            }
        }
        .onChange(of: hasUserScrolled.wrappedValue) { _, scrolled in
            if scrolled && !hasMoreComments && !comments.isEmpty {
                hasMoreComments = true
            }
        }
    }

    private func loadMoreComments(page: UInt? = nil) {
        guard hasMoreComments, !isLoadingMore, initialLoadComplete else { return }

        let nextPage = page ?? (currentPage + 1)
        let pageSize = self.pageSize
        isLoadingMore = true

        Task {
            let startTime = Date()

            do {
                let newComments = try await commentFetcher(nextPage, pageSize)
                let validComments = newComments.compactMap { $0 }
                let remainingTime = max(0, minimumLoadingDuration - Date().timeIntervalSince(startTime))
                if remainingTime > 0 {
                    try? await Task.sleep(nanoseconds: UInt64(remainingTime * 1_000_000_000))
                }

                await MainActor.run {
                    if !validComments.isEmpty {
                        // Merge by mid. Offset pagination over a list other users
                        // are still posting to can re-serve a comment that page N
                        // already returned, so an unfiltered append duplicates rows
                        // (and duplicate mids break `ForEach(id: \.element.mid)` in
                        // the SwiftUI sibling). Matches Android's `loadComments` and
                        // TweetDetailView's own `refreshComments`. Deleted comments are
                        // skipped for the same reason as there: deleting the bottom row
                        // fires a load-more before the delete reaches the server.
                        let existingIds = Set(comments.map { $0.mid })
                        comments.append(contentsOf: validComments.filter {
                            !existingIds.contains($0.mid) && !TweetDeletionRegistry.shared.isDeleted($0.mid)
                        })
                    }

                    if newComments.count < pageSize {
                        hasMoreComments = false
                        if !comments.isEmpty {
                            showNoMoreMessage()
                        }
                    } else if validComments.isEmpty {
                        isLoadingMore = false
                        loadMoreComments(page: nextPage + 1)
                        return
                    } else {
                        hasMoreComments = true
                    }

                    currentPage = nextPage
                    isLoadingMore = false
                }
            } catch {
                let remainingTime = max(0, minimumLoadingDuration - Date().timeIntervalSince(startTime))
                if remainingTime > 0 {
                    try? await Task.sleep(nanoseconds: UInt64(remainingTime * 1_000_000_000))
                }

                await MainActor.run {
                    // A failed request leaves this page available to retry.
                    isLoadingMore = false
                }
            }
        }
    }

    private func handleReachBottom() {
        guard initialLoadComplete, !isLoading, !isLoadingMore, !isRefreshing.wrappedValue,
              hasMoreComments else { return }
        loadMoreComments()
    }

    private func showNoMoreMessage() {
        guard hasUserScrolled.wrappedValue else { return }
        withAnimation(.easeOut(duration: 0.4)) {
            showNoMoreComments = true
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            withAnimation(.easeIn(duration: 0.3)) {
                showNoMoreComments = false
            }
            hasMoreComments = true
        }
    }
}

@available(iOS 16.0, *)
private struct CommentListTableRepresentable: UIViewControllerRepresentable {
    let header: AnyView
    let comments: [Tweet]
    let parentTweet: Tweet
    let hproseInstance: HproseInstance
    let commentsVideoCoordinator: CommentsVideoPlaybackCoordinator
    let commentCount: Int
    let isLoading: Bool
    let isLoadingMore: Bool
    let showNoMoreComments: Bool
    let onReachBottom: () -> Void
    let onAvatarTap: (User) -> Void
    let onShowLogin: () -> Void
    let onShowToast: (String, Bool) -> Void
    let onCommentTap: (Tweet) -> Void

    @Environment(\.refresh) private var refreshAction

    func makeUIViewController(context: Context) -> CommentListTableViewController {
        CommentListTableViewController()
    }

    func updateUIViewController(_ controller: CommentListTableViewController, context: Context) {
        controller.refreshAction = refreshAction
        controller.updateHeader(header)
        controller.update(
            comments: comments,
            parentTweet: parentTweet,
            hproseInstance: hproseInstance,
            commentsVideoCoordinator: commentsVideoCoordinator,
            commentCount: commentCount,
            isLoading: isLoading,
            isLoadingMore: isLoadingMore,
            showNoMoreComments: showNoMoreComments,
            onReachBottom: onReachBottom,
            onAvatarTap: onAvatarTap,
            onShowLogin: onShowLogin,
            onShowToast: onShowToast,
            onCommentTap: onCommentTap
        )
    }
}

private struct DetailTableHeaderHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

/// UIKit measures these markers against the table viewport. SwiftUI scroll-space
/// geometry does not track UITableView's scrolling across the hosting boundary.
@available(iOS 16.0, *)
struct DetailAttachmentVideoMarker: UIViewRepresentable {
    let attachmentIndex: Int
    let videoMid: String

    final class MarkerView: UIView {
        var attachmentIndex = 0
        var videoMid = ""
    }

    func makeUIView(context: Context) -> MarkerView {
        let view = MarkerView()
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: MarkerView, context: Context) {
        view.attachmentIndex = attachmentIndex
        view.videoMid = videoMid
    }
}

@available(iOS 16.0, *)
@MainActor
private final class CommentListTableViewController: UIViewController, UITableViewDataSource, UITableViewDelegate {
    private enum FooterMode: Equatable {
        case none
        case loading
        case noMore
    }

    private enum Row: Hashable {
        case status(CommentStatusCell.State)
        case comment(String)
    }

    private let tableView = UITableView(frame: .zero, style: .plain)
    private var headerHostingController: UIHostingController<AnyView>?
    private var needsHeaderLayout = true
    private var comments: [Tweet] = []
    // The row snapshot installed in UIKit. Change it with `comments` inside the
    // same table transaction, including replacement of the initial loading row.
    private var rows: [Row] = []
    private weak var parentTweet: Tweet?
    private weak var hproseInstance: HproseInstance?
    private weak var commentsVideoCoordinator: CommentsVideoPlaybackCoordinator?
    private var isLoadingMore = false
    private var showNoMoreComments = false
    private var hasSentReachBottomForCommentIds = Set<String>()
    private var lastReportedVideoCommentIds = Set<String>()
    private var visibilityDisplayLink: CADisplayLink?
    private var lastVisibilitySampleTime: CFTimeInterval = 0
    private var isVisibilityUpdateScheduled = false
    private var currentFooterMode: FooterMode = .none
    private var currentFooterWidth: CGFloat = 0

    var refreshAction: RefreshAction?
    private var onReachBottom: (() -> Void)?
    private var onAvatarTap: ((User) -> Void)?
    private var onShowLogin: (() -> Void)?
    private var onShowToast: ((String, Bool) -> Void)?
    private var onCommentTap: ((Tweet) -> Void)?

    private let leadingPadding: CGFloat = 8
    #if targetEnvironment(macCatalyst)
    private let trailingPadding: CGFloat = 16
    #else
    private let trailingPadding: CGFloat = 8
    #endif

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = XTheme.background

        tableView.translatesAutoresizingMaskIntoConstraints = false
        tableView.dataSource = self
        tableView.delegate = self
        tableView.register(TweetTableViewCell.self, forCellReuseIdentifier: TweetTableViewCell.reuseIdentifier)
        tableView.register(CommentStatusCell.self, forCellReuseIdentifier: CommentStatusCell.reuseIdentifier)
        tableView.separatorStyle = .none
        tableView.backgroundColor = XTheme.background
        tableView.showsVerticalScrollIndicator = false
        tableView.alwaysBounceVertical = true
        tableView.keyboardDismissMode = .interactive
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 220
        tableView.contentInsetAdjustmentBehavior = .never

        view.addSubview(tableView)
        NSLayoutConstraint.activate([
            tableView.topAnchor.constraint(equalTo: view.topAnchor),
            tableView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            tableView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            tableView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])

        let refreshControl = UIRefreshControl()
        refreshControl.addTarget(self, action: #selector(refreshComments), for: .valueChanged)
        tableView.refreshControl = refreshControl
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        startVisibilityDisplayLink()
        updateCommentVideoVisibility()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        stopVisibilityDisplayLink()
        clearReportedCommentVideos()
    }

    isolated deinit {
        visibilityDisplayLink?.invalidate()
    }

    @objc private func refreshComments() {
        Task { @MainActor [weak self] in
            await self?.refreshAction?()
            self?.tableView.refreshControl?.endRefreshing()
        }
    }

    func updateHeader(_ header: AnyView) {
        loadViewIfNeeded()
        let content = AnyView(header
            .fixedSize(horizontal: false, vertical: true)
            .background(GeometryReader { geometry in
                Color.clear.preference(key: DetailTableHeaderHeightKey.self, value: geometry.size.height)
            })
            .onPreferenceChange(DetailTableHeaderHeightKey.self) { [weak self] _ in
                // Geometry is an invalidation signal, not the table header's size:
                // UIKit can propose zero height while installing a hosted view.
                DispatchQueue.main.async { [weak self] in
                    self?.setNeedsHeaderLayout()
                }
            }
            .ignoresSafeArea(.container))

        if let headerHostingController {
            headerHostingController.rootView = content
            setNeedsHeaderLayout()
            return
        }

        let hostingController = UIHostingController(rootView: content)
        headerHostingController = hostingController
        addChild(hostingController)
        hostingController.view.backgroundColor = .clear
        hostingController.view.insetsLayoutMarginsFromSafeArea = false
        // UIKit owns the header frame; the hosting view fills that frame after
        // measuring SwiftUI with a concrete width and unconstrained height.
        let container = UIView()
        container.addSubview(hostingController.view)
        tableView.tableHeaderView = container
        hostingController.didMove(toParent: self)
        setNeedsHeaderLayout()
    }

    private func setNeedsHeaderLayout() {
        needsHeaderLayout = true
        view.setNeedsLayout()
    }

    private func layoutHeader() {
        guard let hostingController = headerHostingController,
              let header = tableView.tableHeaderView,
              tableView.bounds.width > 0 else { return }
        needsHeaderLayout = false
        let width = tableView.bounds.width
        let fittingSize = hostingController.sizeThatFits(in: CGSize(
            width: width,
            height: UIView.layoutFittingExpandedSize.height
        ))
        let height = ceil(fittingSize.height)
        let oldHeight = header.frame.height
        guard abs(oldHeight - height) > 0.5 || hostingController.view.frame.width != width else { return }

        let offset = tableView.contentOffset
        hostingController.view.frame = CGRect(x: 0, y: 0, width: width, height: height)
        header.frame.size = CGSize(width: width, height: height)
        tableView.tableHeaderView = header
        // If the reader is already in the comments, a header update above the
        // viewport must keep the same comments in place.
        let delta = offset.y > 0 && offset.y >= oldHeight ? height - oldHeight : 0
        tableView.setContentOffset(CGPoint(x: offset.x, y: offset.y + delta), animated: false)
        scheduleCommentVideoVisibilityUpdate()
    }

    func update(
        comments: [Tweet],
        parentTweet: Tweet,
        hproseInstance: HproseInstance,
        commentsVideoCoordinator: CommentsVideoPlaybackCoordinator,
        commentCount: Int,
        isLoading: Bool,
        isLoadingMore: Bool,
        showNoMoreComments: Bool,
        onReachBottom: @escaping () -> Void,
        onAvatarTap: @escaping (User) -> Void,
        onShowLogin: @escaping () -> Void,
        onShowToast: @escaping (String, Bool) -> Void,
        onCommentTap: @escaping (Tweet) -> Void
    ) {
        let newRows: [Row]
        if comments.isEmpty {
            if commentCount > 0 {
                newRows = isLoading ? [.status(.loading)] : []
            } else {
                newRows = [.status(.empty)]
            }
        } else {
            newRows = comments.map { .comment($0.mid) }
        }
        let difference = newRows.difference(from: rows)

        self.parentTweet = parentTweet
        self.hproseInstance = hproseInstance
        self.commentsVideoCoordinator = commentsVideoCoordinator
        self.isLoadingMore = isLoadingMore
        self.showNoMoreComments = showNoMoreComments
        self.onReachBottom = onReachBottom
        self.onAvatarTap = onAvatarTap
        self.onShowLogin = onShowLogin
        self.onShowToast = onShowToast
        self.onCommentTap = onCommentTap

        tableView.backgroundColor = XTheme.background
        view.backgroundColor = XTheme.background
        if !difference.isEmpty {
            let offset = tableView.contentOffset
            let survivingRows = Set(newRows)
            var anchor: (row: Row, distanceFromTop: CGFloat)?
            // Query the old layout while its data source is still installed.
            for indexPath in (tableView.indexPathsForVisibleRows ?? []).sorted() {
                let row = rows[indexPath.row]
                if survivingRows.contains(row) {
                    anchor = (row, tableView.rectForRow(at: indexPath).minY - offset.y)
                    break
                }
            }

            UIView.performWithoutAnimation {
                tableView.performBatchUpdates {
                    self.comments = comments
                    self.rows = newRows
                    for change in difference {
                        switch change {
                        case .remove(let index, _, _):
                            tableView.deleteRows(at: [IndexPath(row: index, section: 0)], with: .none)
                        case .insert(let index, _, _):
                            tableView.insertRows(at: [IndexPath(row: index, section: 0)], with: .none)
                        }
                    }
                } completion: { [weak self] _ in
                    guard let self else { return }
                    // An appended page changes the previous last row's divider.
                    // Update it after UIKit finishes installing rows, preserving
                    // the cell and any active comment video controller.
                    for case let cell as TweetTableViewCell in self.tableView.visibleCells {
                        if let indexPath = self.tableView.indexPath(for: cell) {
                            self.configure(cell, at: indexPath)
                        }
                    }
                    self.scheduleCommentVideoVisibilityUpdate()
                }
                updateFooter()
                tableView.layoutIfNeeded()

                let targetY: CGFloat
                if let anchor, let index = newRows.firstIndex(of: anchor.row) {
                    targetY = tableView.rectForRow(at: IndexPath(row: index, section: 0)).minY - anchor.distanceFromTop
                } else {
                    // First comments replace a loading/empty row. Preserve the
                    // position within the tweet instead of anchoring to that row.
                    targetY = offset.y
                }
                // Removing rows can make the old position exceed the new bottom.
                let minimumY = -tableView.adjustedContentInset.top
                let maximumY = max(minimumY, tableView.contentSize.height - tableView.bounds.height + tableView.adjustedContentInset.bottom)
                let boundedY = min(max(targetY, minimumY), maximumY)
                if abs(tableView.contentOffset.y - boundedY) > 0.5 {
                    tableView.setContentOffset(CGPoint(x: offset.x, y: boundedY), animated: false)
                }
            }
            scheduleCommentVideoVisibilityUpdate()
        } else {
            self.comments = comments
            updateFooter()
            for cell in tableView.visibleCells {
                if let tweetCell = cell as? TweetTableViewCell {
                    tweetCell.applyTheme()
                }
            }
            updateCommentVideoVisibility()
        }
    }

    private func updateFooter() {
        let mode: FooterMode
        if comments.isEmpty {
            mode = .none
        } else if isLoadingMore {
            mode = .loading
        } else if showNoMoreComments {
            mode = .noMore
        } else {
            mode = .none
        }

        let width = tableView.bounds.width
        guard mode != currentFooterMode || abs(width - currentFooterWidth) > 1 else { return }
        currentFooterMode = mode
        currentFooterWidth = width

        switch mode {
        case .none:
            tableView.tableFooterView = nil

        case .loading:
            let footer = UIView(frame: CGRect(x: 0, y: 0, width: tableView.bounds.width, height: 64))
            footer.backgroundColor = .clear
            let spinner = UIActivityIndicatorView(style: .medium)
            spinner.translatesAutoresizingMaskIntoConstraints = false
            spinner.startAnimating()
            footer.addSubview(spinner)
            NSLayoutConstraint.activate([
                spinner.centerXAnchor.constraint(equalTo: footer.centerXAnchor),
                spinner.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
            ])
            tableView.tableFooterView = footer

        case .noMore:
            let footer = UIView(frame: CGRect(x: 0, y: 0, width: tableView.bounds.width, height: 72))
            footer.backgroundColor = .clear
            let label = UILabel()
            label.translatesAutoresizingMaskIntoConstraints = false
            label.text = NSLocalizedString("No more comments", comment: "Message shown when there are no more comments to load")
            label.textColor = XTheme.secondaryText
            label.font = .systemFont(ofSize: 15, weight: .medium)
            footer.addSubview(label)
            NSLayoutConstraint.activate([
                label.centerXAnchor.constraint(equalTo: footer.centerXAnchor),
                label.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
            ])
            tableView.tableFooterView = footer
        }
    }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        rows.count
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        if case .status(let status) = rows[indexPath.row] {
            let cell = tableView.dequeueReusableCell(withIdentifier: CommentStatusCell.reuseIdentifier, for: indexPath) as? CommentStatusCell
            cell?.configure(state: status)
            return cell ?? UITableViewCell()
        }

        guard let cell = tableView.dequeueReusableCell(
            withIdentifier: TweetTableViewCell.reuseIdentifier,
            for: indexPath
        ) as? TweetTableViewCell else {
            return UITableViewCell()
        }

        configure(cell, at: indexPath)
        return cell
    }

    private func configure(_ cell: TweetTableViewCell, at indexPath: IndexPath) {
        let comment = comments[indexPath.row]
        if let hproseInstance, let parentTweet {
            cell.configure(
                with: comment,
                hproseInstance: hproseInstance,
                isPinned: false,
                isLastItem: indexPath.row == comments.count - 1,
                parentViewController: self,
                leadingPadding: leadingPadding,
                trailingPadding: trailingPadding,
                rowWidth: tableView.bounds.width,
                videoCoordinator: nil,
                onAvatarTap: onAvatarTap,
                onTweetTap: onCommentTap,
                onShowLogin: onShowLogin,
                onShowToast: onShowToast,
                allowDeleteAll: false,
                commentParentTweet: parentTweet
            )
        }
    }

    func tableView(_ tableView: UITableView, estimatedHeightForRowAt indexPath: IndexPath) -> CGFloat {
        // UIKit asks for estimates for the entire list. Only realized rows should
        // pay for text measurement and the full deterministic height calculation.
        if case .status = rows[indexPath.row] { return 148 }
        return 220
    }

    func tableView(_ tableView: UITableView, heightForRowAt indexPath: IndexPath) -> CGFloat {
        heightForRow(at: indexPath) ?? UITableView.automaticDimension
    }

    private func heightForRow(at indexPath: IndexPath) -> CGFloat? {
        guard indexPath.row < rows.count else { return nil }
        if case .status = rows[indexPath.row] { return 148 }
        return TweetTableViewController.calculateTweetHeight(
            for: comments[indexPath.row],
            rowWidth: tableView.bounds.width > 0 ? tableView.bounds.width : UIScreen.main.bounds.width,
            cellHorizontalPadding: leadingPadding + trailingPadding
        )
    }

    func tableView(_ tableView: UITableView, willDisplay cell: UITableViewCell, forRowAt indexPath: IndexPath) {
        guard indexPath.row < comments.count else { return }
        let comment = comments[indexPath.row]
        if indexPath.row == comments.count - 1, hasSentReachBottomForCommentIds.insert(comment.mid).inserted {
            // willDisplay can run inside a representable update. Pagination changes
            // SwiftUI state, so start it after UIKit finishes installing the rows.
            DispatchQueue.main.async { [weak self] in
                self?.onReachBottom?()
            }
        }
        // UIKit is still installing this row here; querying visibleCells from this
        // callback triggers UITableViewAlertForVisibleCellsAccessDuringUpdate.
        scheduleCommentVideoVisibilityUpdate()
    }

    func tableView(_ tableView: UITableView, didEndDisplaying cell: UITableViewCell, forRowAt indexPath: IndexPath) {
        if let tweetCell = cell as? TweetTableViewCell {
            tweetCell.tweetContentView.setMediaVisible(false)
            if let commentId = tweetCell.tweetId {
                hasSentReachBottomForCommentIds.remove(commentId)
                commentsVideoCoordinator?.reportVideoNotVisible(commentId: commentId)
            }
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if needsHeaderLayout || headerHostingController?.view.frame.width != tableView.bounds.width {
            layoutHeader()
        }
        updateFooter()
        scheduleCommentVideoVisibilityUpdate()
    }

    private func startVisibilityDisplayLink() {
        guard visibilityDisplayLink == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(handleVisibilityDisplayLink))
        link.add(to: .main, forMode: .common)
        visibilityDisplayLink = link
    }

    private func stopVisibilityDisplayLink() {
        visibilityDisplayLink?.invalidate()
        visibilityDisplayLink = nil
    }

    @objc private func handleVisibilityDisplayLink(_ link: CADisplayLink) {
        guard link.timestamp - lastVisibilitySampleTime >= FeedPlaybackTuning.videoVisibilityThrottleInterval else { return }
        lastVisibilitySampleTime = link.timestamp
        updateCommentVideoVisibility()
    }

    private func scheduleCommentVideoVisibilityUpdate() {
        guard !isVisibilityUpdateScheduled else { return }
        isVisibilityUpdateScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.isVisibilityUpdateScheduled = false
            self.updateCommentVideoVisibility()
        }
    }

    private func updateCommentVideoVisibility() {
        // A queued scan means UIKit is still completing a reload/layout callback.
        // Let the scheduled next-run-loop scan observe the stable visible-cell set.
        guard !isVisibilityUpdateScheduled else { return }
        guard view.window != nil, let parentTweet else { return }
        guard let window = view.window else { return }
        let visibleRect = tableView.convert(tableView.bounds, to: window).intersection(window.bounds)
        var reportedNow = Set<String>()

        if let header = tableView.tableHeaderView {
            updateAttachmentVideoVisibility(in: header, visibleRect: visibleRect, window: window, reportedNow: &reportedNow)
        }

        for cell in tableView.visibleCells {
            guard let tweetCell = cell as? TweetTableViewCell,
                  let indexPath = tableView.indexPath(for: tweetCell),
                  indexPath.row < comments.count else { continue }

            let comment = comments[indexPath.row]
            let cellFrame = tweetCell.convert(tweetCell.bounds, to: window)
            let visibleHeight = max(0, cellFrame.intersection(visibleRect).height)
            let ratio = cellFrame.height > 0 ? visibleHeight / cellFrame.height : 0
            let isVisible = ratio > 0

            tweetCell.tweetContentView.setMediaVisible(isVisible)
            _ = tweetCell.tweetContentView.mediaVisibilityIdentifiers(
                visibleRect: visibleRect,
                coordinateSpace: window
            )

            guard let video = firstVideoAttachment(in: comment) else { continue }
            if isVisible {
                reportedNow.insert(comment.mid)
                commentsVideoCoordinator?.reportVideoVisible(
                    commentId: comment.mid,
                    outerTweetId: parentTweet.mid,
                    videoMid: video.attachment.mid,
                    attachmentIndex: video.index,
                    visibilityRatio: ratio,
                    yPosition: cellFrame.minY
                )
            }
        }

        for staleId in lastReportedVideoCommentIds.subtracting(reportedNow) {
            commentsVideoCoordinator?.reportVideoNotVisible(commentId: staleId)
        }
        lastReportedVideoCommentIds = reportedNow
    }

    private func clearReportedCommentVideos() {
        for commentId in lastReportedVideoCommentIds {
            commentsVideoCoordinator?.reportVideoNotVisible(commentId: commentId)
        }
        lastReportedVideoCommentIds.removeAll()
    }

    private func updateAttachmentVideoVisibility(in view: UIView, visibleRect: CGRect, window: UIWindow, reportedNow: inout Set<String>) {
        if let grid = view as? MediaGridUIView,
           let coordinator = commentsVideoCoordinator,
           let parentTweet,
           let tweetId = grid.reportEmbeddedVideoVisibility(
               to: coordinator,
               outerTweetId: parentTweet.mid,
               visibleRect: visibleRect,
               coordinateSpace: window
           ) {
            reportedNow.insert(tweetId)
            return
        }
        if let marker = view as? DetailAttachmentVideoMarker.MarkerView {
            let frame = marker.convert(marker.bounds, to: window)
            let visibleHeight = max(0, frame.intersection(visibleRect).height)
            let ratio = frame.height > 0 ? visibleHeight / frame.height : 0
            if ratio > 0 {
                commentsVideoCoordinator?.reportAttachmentVideoVisible(
                    attachmentIndex: marker.attachmentIndex,
                    videoMid: marker.videoMid,
                    visibilityRatio: ratio,
                    yPosition: frame.minY
                )
            } else {
                commentsVideoCoordinator?.reportAttachmentVideoNotVisible(attachmentIndex: marker.attachmentIndex)
            }
            return
        }
        for subview in view.subviews {
            updateAttachmentVideoVisibility(in: subview, visibleRect: visibleRect, window: window, reportedNow: &reportedNow)
        }
    }

    private func firstVideoAttachment(in comment: Tweet) -> (index: Int, attachment: MimeiFileType)? {
        guard let attachments = comment.attachments else { return nil }
        for (index, attachment) in attachments.enumerated() where attachment.type == .video || attachment.type == .hls_video {
            return (index, attachment)
        }
        return nil
    }
}

@available(iOS 16.0, *)
private final class CommentStatusCell: UITableViewCell {
    enum State: Hashable {
        case loading
        case empty
    }

    static let reuseIdentifier = "CommentStatusCell"

    private let stack = UIStackView()
    private let imageViewIcon = UIImageView()
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let label = UILabel()

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        selectionStyle = .none
        backgroundColor = XTheme.background
        contentView.backgroundColor = XTheme.background

        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 12
        contentView.addSubview(stack)

        imageViewIcon.tintColor = XTheme.secondaryText
        imageViewIcon.contentMode = .scaleAspectFit
        spinner.hidesWhenStopped = true
        label.font = .preferredFont(forTextStyle: .subheadline)
        label.textColor = XTheme.secondaryText

        stack.addArrangedSubview(spinner)
        stack.addArrangedSubview(imageViewIcon)
        stack.addArrangedSubview(label)

        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: contentView.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: contentView.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: contentView.trailingAnchor, constant: -16),
            contentView.heightAnchor.constraint(greaterThanOrEqualToConstant: 148),
            imageViewIcon.widthAnchor.constraint(equalToConstant: 44),
            imageViewIcon.heightAnchor.constraint(equalToConstant: 44),
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(state: State) {
        backgroundColor = XTheme.background
        contentView.backgroundColor = XTheme.background

        switch state {
        case .loading:
            spinner.startAnimating()
            imageViewIcon.isHidden = true
            label.text = NSLocalizedString("Loading comments...", comment: "Loading comments message")
        case .empty:
            spinner.stopAnimating()
            imageViewIcon.isHidden = false
            imageViewIcon.image = UIImage(systemName: "bubble.left")
            label.text = NSLocalizedString("No comment yet", comment: "No comment available message")
        }
    }
}

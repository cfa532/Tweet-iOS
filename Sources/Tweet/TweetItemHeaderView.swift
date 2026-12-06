import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// One attachment of the edit draft. Retained attachments live only here; new media
/// stays in the picker selections, which this names by identity.
private enum DraftAttachment: Hashable {
    case retained(MimeiFileType)
    case pickerItem(PhotosPickerItem)
    case cameraImage(ObjectIdentifier)
    case cameraVideo(URL)
    case document(UUID)
}

/// Moves the dragged attachment to the position of the one it is dragged over.
private struct DraftAttachmentDropDelegate: DropDelegate {
    let target: DraftAttachment
    @Binding var order: [DraftAttachment]
    @Binding var dragged: DraftAttachment?

    func dropEntered(info: DropInfo) {
        guard let dragged, dragged != target,
              let from = order.firstIndex(of: dragged),
              let to = order.firstIndex(of: target) else { return }
        withAnimation {
            order.move(fromOffsets: IndexSet(integer: from), toOffset: to > from ? to + 1 : to)
        }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .move) }

    func performDrop(info: DropInfo) -> Bool {
        dragged = nil
        return true
    }
}

/// Edits tweet text and attachments, keeping the draft open until the write is confirmed.
struct AdminTweetContentEditSheet: View {
    @ObservedObject var tweet: Tweet
    @EnvironmentObject private var hproseInstance: HproseInstance
    @Environment(\.dismiss) private var dismiss
    @State private var text: String
    @State private var embeddedTweet: TweetRecord?
    @State private var showEmbedSheet = false
    /// Every attachment in publication order; the user can drag any one to any position.
    @State private var order: [DraftAttachment]
    @State private var draggedAttachment: DraftAttachment?
    @State private var selectedItems: [PhotosPickerItem] = []
    @State private var selectedImages: [UIImage] = []
    @State private var selectedVideos: [URL] = []
    @State private var selectedDocuments: [DocumentFile] = []
    @State private var showCamera = false
    @FocusState private var isEditorFocused: Bool
    @State private var saving = false
    @State private var pendingAttachmentEditID: UUID?
    @State private var showCancelConfirmation = false
    @State private var showErrorAlert = false
    @State private var errorMessage = ""

    init(tweet: Tweet) {
        self.tweet = tweet
        _text = State(initialValue: tweet.content ?? "")
        _order = State(initialValue: (tweet.attachments ?? []).map(DraftAttachment.retained))
        if let id = tweet.originalTweetId, let authorId = tweet.originalAuthorId {
            _embeddedTweet = State(initialValue: Tweet.getInstance(for: id).map(TweetRecord.init(tweet:))
                ?? TweetRecord(mid: id, authorId: authorId))
        }
    }

    private var embedEdit: TweetEmbedEdit? {
        let reference = TweetEmbedEdit(tweetId: embeddedTweet?.mid ?? "", authorId: embeddedTweet?.authorId ?? "")
        let original = TweetEmbedEdit(tweetId: tweet.originalTweetId ?? "", authorId: tweet.originalAuthorId ?? "")
        return reference == original ? nil : reference
    }

    private var retainedAttachments: [MimeiFileType] {
        order.compactMap { if case .retained(let media) = $0 { media } else { nil } }
    }

    /// New media in the pickers' own order; the draft order is kept in step with it.
    private var selectedAttachments: [DraftAttachment] {
        selectedItems.map(DraftAttachment.pickerItem)
            + selectedImages.map { .cameraImage(ObjectIdentifier($0)) }
            + selectedVideos.map(DraftAttachment.cameraVideo)
            + selectedDocuments.map { .document($0.id) }
    }

    private var hasNewMedia: Bool {
        !selectedItems.isEmpty || !selectedImages.isEmpty || !selectedVideos.isEmpty
    }

    private var hasUnsavedChanges: Bool {
        pendingAttachmentEditID != nil
            || text != (tweet.content ?? "")
            || retainedAttachments != (tweet.attachments ?? [])
            || hasNewMedia
            || !selectedDocuments.isEmpty
            || embedEdit != nil
    }

    private var mediaBaseUrl: URL {
        tweet.author?.baseUrl ?? hproseInstance.appUser.baseUrl ?? HproseInstance.baseUrl
    }

    var body: some View {
        NavigationStack {
            editorContent
                #if targetEnvironment(macCatalyst)
                .toolbar(.hidden, for: .navigationBar)
                #else
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .appSheetControls(
                    leading: cancelButton,
                    title: Text("Edit (admin)").font(.headline),
                    trailing: saveButton
                )
                .appToolbar {
                    ToolbarItemGroup(placement: .keyboard) {
                        Spacer()
                        Button(NSLocalizedString("Done", comment: "Dismiss keyboard")) {
                            isEditorFocused = false
                        }
                    }
                }
        }
        .interactiveDismissDisabled(saving || hasUnsavedChanges || showEmbedSheet)
        .alert("Unsaved Changes", isPresented: $showCancelConfirmation) {
            Button("Discard Changes", role: .destructive, action: discardChanges)
            Button("Keep Editing", role: .cancel) { }
        } message: {
            Text("You have unsaved changes. Are you sure you want to exit without saving?")
        }
        .overlay {
            if saving {
                ZStack {
                    Color.black.opacity(0.08).ignoresSafeArea()
                    ProgressView("Saving...")
                        .padding(12)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10))
                }
            }
        }
        .alert("Error", isPresented: $showErrorAlert) {
            Button("OK", role: .cancel) { }
        } message: {
            Text(errorMessage)
        }
        // The pickers report rejected files, such as an oversized one, this way.
        .onReceive(NotificationCenter.default.publisher(for: .errorOccurred)) { notification in
            guard let error = notification.object as? Error else { return }
            errorMessage = ErrorMessageHelper.userFriendlyMessage(from: error)
            showErrorAlert = true
        }
        .appFullScreenCover(isPresented: $showCamera) {
            CameraView { image, videoURL in
                if let image { selectedImages.append(image) }
                if let videoURL { selectedVideos.append(videoURL) }
            }
        }
        .overlay {
            if showEmbedSheet {
                // Keep this small picker inside the editor. A nested Catalyst
                // sheet creates another native scene before its fields can appear.
                ZStack {
                    Color.black.opacity(0.25).ignoresSafeArea()
                    EmbeddedTweetPicker(embeddedTweet: embeddedTweet, editedTweetId: tweet.mid,
                                        onCancel: { showEmbedSheet = false }) { selected in
                        embeddedTweet = selected
                        showEmbedSheet = false
                    }
                    .padding(20)
                    .frame(maxWidth: 400)
                    .background(Color.themeBackground, in: RoundedRectangle(cornerRadius: 12))
                    .padding(24)
                    .accessibilityAddTraits(.isModal)
                }
            }
        }
    }

    private var editorContent: some View {
        ScrollView {
            VStack(spacing: 0) {
                TextEditor(text: $text)
                    .frame(minHeight: 191, maxHeight: 333)
                    .padding()
                    .focused($isEditorFocused)
                attachmentPreviews
                embeddedTweetPreview
                attachmentToolbar
            }
        }
        .disabled(saving || showEmbedSheet)
        .scrollDismissesKeyboard(.interactively)
        // While typing, let the TextEditor scroll long text instead of the outer ScrollView.
        .scrollDisabled(isEditorFocused)
    }

    private var cancelButton: some View {
        Button("Cancel") {
            if hasUnsavedChanges {
                showCancelConfirmation = true
            } else {
                dismiss()
            }
        }
        .disabled(saving || showEmbedSheet)
    }

    private var saveButton: some View {
        Button("Save", action: save)
            .disabled(saving || showEmbedSheet)
    }

    private var attachmentPreviews: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 4), spacing: 8) {
            ForEach(order, id: \.self) { entry in
                attachmentTile(entry)
                    .opacity(draggedAttachment == entry ? 0.5 : 1)
                    .onDrag {
                        draggedAttachment = entry
                        return NSItemProvider(object: "attachment" as NSString)
                    }
                    .onDrop(of: [.text], delegate: DraftAttachmentDropDelegate(
                        target: entry, order: $order, dragged: $draggedAttachment))
            }
        }
        // A drop between tiles still ends the drag.
        .onDrop(of: [.text], isTargeted: nil) { _ in
            draggedAttachment = nil
            return true
        }
        .padding(.horizontal)
        .padding(.bottom, 8)
        // Picking adds new media at the end and deselecting drops it; the user's
        // arrangement of everything else is kept.
        .onChange(of: selectedAttachments) { _, selected in
            order = order.filter { entry in
                if case .retained = entry { return true }
                return selected.contains(entry)
            } + selected.filter { !order.contains($0) }
        }
    }

    @ViewBuilder
    private func attachmentTile(_ entry: DraftAttachment) -> some View {
        switch entry {
        case .retained(let media):
            MediaPreviewItem(attachment: media, baseUrl: mediaBaseUrl) {
                order.removeAll { $0 == entry }
            }
        case .pickerItem(let item):
            MediaPreviewItem(item: item) {
                if let itemId = item.itemIdentifier { ThumbnailView.clearCacheForItem(itemId) }
                selectedItems.removeAll { $0 == item }
            }
        case .cameraImage(let id):
            if let image = selectedImages.first(where: { ObjectIdentifier($0) == id }) {
                MediaPreviewItem(image: image) {
                    selectedImages.removeAll { ObjectIdentifier($0) == id }
                }
            }
        case .cameraVideo(let url):
            MediaPreviewItem(videoURL: url) {
                selectedVideos.removeAll { $0 == url }
            }
        case .document(let id):
            if let document = selectedDocuments.first(where: { $0.id == id }) {
                MediaPreviewItem(document: document) {
                    selectedDocuments.removeAll { $0.id == id }
                }
            }
        }
    }

    private var attachmentToolbar: some View {
        HStack(spacing: 20) {
            MediaPicker(
                selectedItems: $selectedItems,
                selectedImages: $selectedImages,
                selectedVideos: $selectedVideos,
                showCamera: $showCamera,
                maxSelectionCount: 20,
                supportedTypes: [.image, .movie]
            )
            DocumentPickerButton(
                selectedDocuments: $selectedDocuments,
                allowedTypes: [.pdf, .text, .zip],
                icon: "doc.fill",
                color: .blue
            )
            Button {
                isEditorFocused = false
                showEmbedSheet = true
            } label: {
                EmbedTweetIcon()
                    .foregroundStyle(.blue)
            }
            .accessibilityLabel("Embed Tweet")
            .disabled(tweet.quotedCommentAuthorId != nil)
            Spacer()
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(Color.themeBackground)
        .overlay(
            Rectangle()
                .frame(height: 1)
                .foregroundColor(Color.themeBorder),
            alignment: .top
        )
    }

    @ViewBuilder
    private var embeddedTweetPreview: some View {
        if let embeddedTweet {
            HStack(alignment: .top, spacing: 12) {
                Button {
                    isEditorFocused = false
                    showEmbedSheet = true
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        EmbeddedTweetAuthorName(user: User.getInstance(mid: embeddedTweet.authorId))
                        Text([embeddedTweet.title, embeddedTweet.content].compactMap { $0 }
                            .first { !$0.isEmpty } ?? embeddedTweet.mid)
                            .lineLimit(4)
                            .multilineTextAlignment(.leading)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .accessibilityLabel("Edit Embedded Tweet")
                .disabled(tweet.quotedCommentAuthorId != nil)
                Button { self.embeddedTweet = nil } label: {
                    Image(systemName: "xmark.circle.fill")
                }
                .accessibilityLabel("Remove Embedded Tweet")
                .disabled(tweet.quotedCommentAuthorId != nil)
            }
            .padding()
            .background(Color(uiColor: XTheme.quotedTweetSurface), in: RoundedRectangle(cornerRadius: 8))
            .padding(.horizontal)
            .padding(.bottom, 8)
            if tweet.quotedCommentAuthorId != nil {
                Text("The embedded tweet of a forwarded comment cannot be changed.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal)
            }
        }
    }

    private func save() {
        guard !saving else { return }
        saving = true
        Task {
            defer { saving = false }
            do {
                // Prepare new media in the arranged order, naming every attachment so
                // the edit publishes them in that order.
                var itemData: [MediaUploadHelper.ItemData] = []
                var attachmentOrder: [String] = []
                for entry in order {
                    let prepared: MediaUploadHelper.ItemData?
                    switch entry {
                    case .retained(let media):
                        attachmentOrder.append(media.mid)
                        continue
                    case .pickerItem(let item):
                        prepared = try await MediaUploadHelper.itemData(for: item)
                    case .cameraImage(let id):
                        prepared = selectedImages.first { ObjectIdentifier($0) == id }
                            .flatMap(MediaUploadHelper.itemData(forCameraImage:))
                    case .cameraVideo(let url):
                        prepared = try MediaUploadHelper.itemData(forCameraVideo: url)
                    case .document(let id):
                        prepared = selectedDocuments.first { $0.id == id }.map { MediaUploadHelper.itemData(for: $0) }
                    }
                    if let prepared {
                        itemData.append(prepared)
                        attachmentOrder.append(prepared.identifier)
                    }
                }
                var record = TweetRecord(tweet: tweet)
                record.content = text
                let uploads = hproseInstance.uploadManager
                if itemData.isEmpty {
                    try await discardPendingAttachmentEdit()
                    let attachmentsChanged = retainedAttachments != (tweet.attachments ?? [])
                    let attachments = attachmentsChanged ? retainedAttachments.map(MediaRecord.init(media:)) : nil
                    try await uploads.saveTweetEdit(record, attachments: attachments, embedEdit: embedEdit)
                } else {
                    // Reuse the draft checkpoint on an explicit retry from this editor.
                    let id = pendingAttachmentEditID ?? UUID()
                    pendingAttachmentEditID = id
                    try await uploads.submitTweetEdit(
                        record,
                        retainedAttachments: retainedAttachments.map(MediaRecord.init(media:)),
                        itemData: itemData,
                        attachmentOrder: attachmentOrder,
                        id: id,
                        embedEdit: embedEdit
                    )
                    pendingAttachmentEditID = nil
                }
                dismiss()
            } catch {
                errorMessage = ErrorMessageHelper.userFriendlyMessage(from: error)
                showErrorAlert = true
            }
        }
    }
    private func discardPendingAttachmentEdit() async throws {
        guard let pendingAttachmentEditID else { return }
        try await hproseInstance.uploadManager.removePendingUpload(id: pendingAttachmentEditID)
        self.pendingAttachmentEditID = nil
    }

    private func discardChanges() {
        saving = true
        Task {
            defer { saving = false }
            do {
                try await discardPendingAttachmentEdit()
                dismiss()
            } catch {
                errorMessage = ErrorMessageHelper.userFriendlyMessage(from: error)
                showErrorAlert = true
            }
        }
    }
}

/// Observe the shared author so ID-only selections update when the profile loads.
private struct EmbeddedTweetAuthorName: View {
    @ObservedObject var user: User
    @EnvironmentObject private var hproseInstance: HproseInstance

    var body: some View {
        Text([user.name, user.username].compactMap { $0 }.first { !$0.isEmpty } ?? user.mid)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.primary)
            .task(id: user.mid) {
                guard [user.name, user.username].allSatisfy({ $0?.isEmpty != false }) else { return }
                _ = try? await hproseInstance.fetchUser(user.mid)
            }
    }
}

/// The same card-and-plus artwork used by TweetWeb's embed toolbar button.
private struct EmbedTweetIcon: View {
    var body: some View {
        Path { path in
            path.addRoundedRect(in: CGRect(x: 3, y: 4, width: 18, height: 16), cornerSize: CGSize(width: 2, height: 2))
            path.move(to: CGPoint(x: 3, y: 9))
            path.addLine(to: CGPoint(x: 21, y: 9))
        }
        .stroke(style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round))
        .frame(width: 24, height: 24)
        .scaleEffect(21.0 / 24.0)
        .frame(width: 21, height: 20)
        .overlay(alignment: .bottomTrailing) {
            Path { path in
                path.move(to: CGPoint(x: 6, y: 2))
                path.addLine(to: CGPoint(x: 6, y: 10))
                path.move(to: CGPoint(x: 2, y: 6))
                path.addLine(to: CGPoint(x: 10, y: 6))
            }
            .stroke(style: StrokeStyle(lineWidth: 1.8, lineCap: .round))
            .frame(width: 12, height: 12)
            .background(Color.themeBackground, in: RoundedRectangle(cornerRadius: 3))
            .offset(x: 4, y: 1)
        }
    }
}

/// Shared by the iOS and Catalyst corner-menu editor. Resolve the IDs before
/// changing the draft, so a failed lookup leaves its existing embed intact.
private struct EmbeddedTweetPicker: View {
    @EnvironmentObject private var hproseInstance: HproseInstance
    @State private var tweetId: String
    @State private var authorId: String
    @State private var loading = false
    @State private var errorMessage: String?
    let editedTweetId: String
    let onCancel: () -> Void
    let onSelect: (TweetRecord) -> Void

    init(embeddedTweet: TweetRecord?, editedTweetId: String, onCancel: @escaping () -> Void,
         onSelect: @escaping (TweetRecord) -> Void) {
        _tweetId = State(initialValue: embeddedTweet?.mid ?? "")
        _authorId = State(initialValue: embeddedTweet?.authorId ?? "")
        self.editedTweetId = editedTweetId
        self.onCancel = onCancel
        self.onSelect = onSelect
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(spacing: 12) {
                TextField("Tweet ID", text: $tweetId)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField("User ID (optional)", text: $authorId)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }
            .textFieldStyle(.roundedBorder)
            .disabled(loading)
            if let errorMessage {
                Text(errorMessage).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button("Cancel", action: onCancel)
                    .buttonStyle(.bordered)
                    .disabled(loading)
                Spacer()
                if loading { ProgressView() }
                Button("Add Embed", action: selectTweet)
                    .buttonStyle(.borderedProminent)
                    .disabled(loading || tweetId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }

    private func selectTweet() {
        let id = tweetId.trimmingCharacters(in: .whitespacesAndNewlines)
        let userId = authorId.trimmingCharacters(in: .whitespacesAndNewlines)
        let validCharacters = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-")
        guard !id.isEmpty, id.unicodeScalars.allSatisfy(validCharacters.contains),
              userId.unicodeScalars.allSatisfy(validCharacters.contains) else {
            errorMessage = NSLocalizedString("Enter a valid tweet ID and user ID.", comment: "Embed validation")
            return
        }
        guard id != editedTweetId else {
            errorMessage = NSLocalizedString("A tweet cannot embed itself.", comment: "Embed validation")
            return
        }
        errorMessage = nil
        loading = true
        Task { @MainActor in
            defer { loading = false }
            do {
                guard let selected = try await hproseInstance.tweetForEmbedding(tweetId: id, authorId: userId.isEmpty ? nil : userId) else {
                    errorMessage = NSLocalizedString("Original tweet not found", comment: "Embed lookup error")
                    return
                }
                guard userId.isEmpty || selected.authorId == userId else {
                    errorMessage = NSLocalizedString("The tweet does not belong to this user.", comment: "Embed validation")
                    return
                }
                onSelect(TweetRecord(tweet: selected))
            } catch {
                errorMessage = ErrorMessageHelper.userFriendlyMessage(from: error)
            }
        }
    }
}

// Shared with TweetWeb and Android: floor elapsed seconds, then use completed
// minutes/hours/days/weeks, 30-day months, and 365-day years.
enum TweetRelativeTime {
    static func text(from timestamp: Date, at now: Date = Date()) -> String {
        let seconds = Int(floor(now.timeIntervalSince(timestamp)))
        let minutes = seconds / 60
        let hours = minutes / 60
        let days = hours / 24
        let weeks = days / 7
        let months = days / 30
        let years = days / 365

        if seconds < 60 { return "%@s".localizedFormat(String(seconds)) }
        if minutes < 60 { return "%@m".localizedFormat(String(minutes)) }
        if hours < 24 { return "%@h".localizedFormat(String(hours)) }
        if days < 7 { return "%@d".localizedFormat(String(days)) }
        if months < 1 { return "%@w".localizedFormat(String(weeks)) }
        if years < 1 { return "%@mo".localizedFormat(String(months)) }
        return "%@y".localizedFormat(String(years))
    }

    // One tick per minute for every post. Posts under a minute old used to tick every
    // second so the seconds label counted up, which woke each visible header (and, in the
    // UIKit cells, re-ran the header layout check) every second for little value. A new
    // post's "Ns" label may now lag up to a minute before it becomes "1m".
    static let refreshInterval: TimeInterval = 60
}

struct TweetItemHeaderView: View {
    @ObservedObject var tweet: Tweet
    @Environment(\.scenePhase) private var scenePhase
    @State private var now = Date()

    var body: some View {
        AuthorNameView(author: tweet.displayedAuthor, timeDifference: TweetRelativeTime.text(from: tweet.timestamp, at: now))
            .lineLimit(2)
            .truncationMode(.tail)
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            // SwiftUI cancels the clock when this header disappears or the scene
            // becomes inactive, and refreshes immediately on return.
            .task(id: scenePhase == .active ? tweet.timestamp : nil) {
                guard scenePhase == .active else { return }
                while !Task.isCancelled {
                    now = Date()
                    do {
                        try await Task.sleep(for: .seconds(TweetRelativeTime.refreshInterval))
                    } catch {
                        return
                    }
                }
            }
    }
}

@available(iOS 16.0, *)
struct TweetMenu: View {
    typealias DeleteConfirmationPresenter = (@escaping () -> Void) -> Void

    @ObservedObject var tweet: Tweet
    let editTweet: Tweet?
    let isPinned: Bool
    let showDeleteButton: Bool
    let onShareTap: (() -> Void)?
    let onShowLogin: (() -> Void)?
    let onFilterTap: (() -> Void)?
    let onReportTap: (() -> Void)?
    let onDeleteTap: DeleteConfirmationPresenter?
    @Environment(\.dismiss) private var dismiss
    @StateObject private var appUser = HproseInstance.shared.appUser
    @EnvironmentObject private var hproseInstance: HproseInstance
    @State private var isCurrentlyPinned: Bool
    @State private var isPressed = false
    @State private var showReportSheet = false
    @State private var showFilterSheet = false
    @State private var showAdminEditSheet = false
    @State private var showDeleteConfirmation = false
    
    init(
        tweet: Tweet,
        editTweet: Tweet? = nil,
        isPinned: Bool,
        showDeleteButton: Bool = false,
        onShareTap: (() -> Void)? = nil,
        onShowLogin: (() -> Void)? = nil,
        onFilterTap: (() -> Void)? = nil,
        onReportTap: (() -> Void)? = nil,
        onDeleteTap: DeleteConfirmationPresenter? = nil
    ) {
        self.tweet = tweet
        self.editTweet = editTweet
        self.isPinned = isPinned
        self.showDeleteButton = showDeleteButton
        self.onShareTap = onShareTap
        self.onShowLogin = onShowLogin
        self.onFilterTap = onFilterTap
        self.onReportTap = onReportTap
        self.onDeleteTap = onDeleteTap
        self._isCurrentlyPinned = State(initialValue: isPinned)
    }

    private var immediateActions: [UIAction] {
        var actions = [UIAction(title: truncatedTweetId(tweet.mid), image: UIImage(systemName: "doc.on.clipboard")) { _ in
            UIPasteboard.general.string = tweet.mid
        }]
        // Pin/Unpin sits above Share, matching the feed cell's menu order.
        if tweet.authorId == appUser.mid {
            let pinTitle = isCurrentlyPinned ? NSLocalizedString("Unpin", comment: "Menu item") : NSLocalizedString("Pin", comment: "Menu item")
            actions.append(UIAction(title: pinTitle, image: UIImage(systemName: isCurrentlyPinned ? "pin.slash" : "pin")) { _ in
                togglePin()
            })
        }
        actions.append(UIAction(title: NSLocalizedString("Share", comment: "Menu item"), image: UIImage(systemName: "square.and.arrow.up")) { _ in
            onShareTap?()
        })
        actions.append(UIAction(title: NSLocalizedString("Filter Content", comment: "Menu item"), image: UIImage(systemName: "line.3.horizontal.decrease.circle")) { _ in
            guard requireAuthenticatedForWrite() else { return }
            if let onFilterTap {
                onFilterTap()
            } else {
                showFilterSheet = true
            }
        })
        if Gadget.isResearchAdminUser(appUser) {
            actions.append(UIAction(title: NSLocalizedString("Edit (admin)", comment: "Admin research menu"), image: UIImage(systemName: "pencil.line")) { _ in
                showAdminEditSheet = true
            })
        }
        if tweet.authorId != appUser.mid {
            actions.append(UIAction(title: NSLocalizedString("Report Tweet", comment: "Menu item"), image: UIImage(systemName: "flag")) { _ in
                guard requireAuthenticatedForWrite() else { return }
                if let onReportTap {
                    onReportTap()
                } else {
                    showReportSheet = true
                }
            })
        }
        if tweet.authorId == appUser.mid {
            let privacyTitle = tweet.isPrivate == true ? NSLocalizedString("Make Public", comment: "Menu item") : NSLocalizedString("Make Private", comment: "Menu item")
            actions.append(UIAction(title: privacyTitle, image: UIImage(systemName: tweet.isPrivate == true ? "globe" : "lock")) { _ in
                togglePrivacy()
            })
        }
        if showDeleteButton {
            actions.append(UIAction(title: NSLocalizedString("Delete", comment: "Menu item"), image: UIImage(systemName: "trash"), attributes: .destructive) { _ in
                guard requireAuthenticatedForWrite() else { return }
                if let onDeleteTap {
                    onDeleteTap {
                        Task { try? await deleteTweet(tweet) }
                    }
                } else {
                    showDeleteConfirmation = true
                }
            })
        }
        return actions
    }

    private func togglePin() {
        guard requireAuthenticatedForWrite() else { return }
        let previousPinStatus = isCurrentlyPinned
        let intendedPinStatus = !previousPinStatus
        isCurrentlyPinned = intendedPinStatus
        NotificationCenter.default.post(
            name: .tweetPinStatusChanged,
            object: nil,
            userInfo: ["tweetId": tweet.mid, "isPinned": intendedPinStatus]
        )

        Task {
            do {
                guard let pinned = try await hproseInstance.togglePinnedTweet(tweetId: tweet.mid) else {
                    throw NSError(
                        domain: "PinToggle",
                        code: -1,
                        userInfo: [NSLocalizedDescriptionKey: NSLocalizedString("Failed to update pinned tweet", comment: "Pin tweet error")]
                    )
                }
                if pinned != intendedPinStatus {
                    await MainActor.run {
                        isCurrentlyPinned = pinned
                        NotificationCenter.default.post(
                            name: .tweetPinStatusChanged,
                            object: nil,
                            userInfo: ["tweetId": tweet.mid, "isPinned": pinned]
                        )
                    }
                }
            } catch {
                let message = ErrorMessageHelper.userFriendlyMessage(from: error)
                await MainActor.run {
                    isCurrentlyPinned = previousPinStatus
                    NotificationCenter.default.post(
                        name: .tweetPinStatusChanged,
                        object: nil,
                        userInfo: ["tweetId": tweet.mid, "isPinned": previousPinStatus]
                    )
                    NotificationCenter.default.post(
                        name: .errorOccurred,
                        object: NSError(domain: "PinToggle", code: -1, userInfo: [NSLocalizedDescriptionKey: message])
                    )
                }
            }
        }
    }

    private func togglePrivacy() {
        guard requireAuthenticatedForWrite() else { return }
        Task {
            guard let isPrivate = try? await hproseInstance.toggleTweetPrivacy(tweetId: tweet.mid) else { return }
            await MainActor.run {
                tweet.isPrivate = isPrivate
                TweetCacheManager.shared.saveTweet(tweet, userId: tweet.authorId)
                NotificationCenter.default.post(name: .tweetPrivacyChanged, object: nil, userInfo: ["tweetId": tweet.mid])
            }
        }
    }
    
    var body: some View {
        ZStack(alignment: .topTrailing) {
            if false {
                Menu {
                Button(action: {
                    UIPasteboard.general.string = tweet.mid
                }) {
                    Label(truncatedTweetId(tweet.mid), systemImage: "doc.on.clipboard")
                }

                Button(action: {
                    onShareTap?()
                }) {
                    Label(LocalizedStringKey("Share"), systemImage: "square.and.arrow.up")
                }
                
                // Content filtering option
                Button(action: {
                    guard requireAuthenticatedForWrite() else { return }
                    showFilterSheet = true
                }) {
                    Label(LocalizedStringKey("Filter Content"), systemImage: "line.3.horizontal.decrease.circle")
                }
                
                // Report tweet option (only show for tweets not authored by current user)
                if tweet.authorId != appUser.mid {
                    Button(action: {
                        guard requireAuthenticatedForWrite() else { return }
                        showReportSheet = true
                    }) {
                        Label(LocalizedStringKey("Report Tweet"), systemImage: "flag")
                    }
                }

                if Gadget.isResearchAdminUser(appUser) {
                    Button(action: { showAdminEditSheet = true }) {
                        Label("Edit (admin)", systemImage: "pencil.line")
                    }
                }
                
                if tweet.authorId == appUser.mid {
                    Button(action: {
                        Task {
                            do {
                                if let isPinned = try await hproseInstance.togglePinnedTweet(tweetId: tweet.mid) {
                                    print("DEBUG: [TweetMenu] Pin toggle successful - isPinned: \(isPinned), tweetId: \(tweet.mid)")
                                    isCurrentlyPinned = isPinned
                                    NotificationCenter.default.post(
                                        name: .tweetPinStatusChanged,
                                        object: nil,
                                        userInfo: [
                                            "tweetId": tweet.mid,
                                            "isPinned": isPinned
                                        ]
                                    )
                                } else {
                                    print("DEBUG: [TweetMenu] Pin toggle returned nil for tweet: \(tweet.mid)")
                                }
                            } catch {
                                print("DEBUG: [TweetMenu] Pin toggle failed: \(error)")
                                // Show error toast
                                await MainActor.run {
                                    NotificationCenter.default.post(
                                        name: .errorOccurred,
                                        object: NSError(domain: "PinToggle", code: -1, userInfo: [NSLocalizedDescriptionKey: String(format: NSLocalizedString("Failed to update pin status: %@", comment: ""), ErrorMessageHelper.userFriendlyMessage(from: error))])
                                    )
                                }
                            }
                        }
                    }) {
                        if isCurrentlyPinned {
                            Label(LocalizedStringKey("Unpin"), systemImage: "pin.slash")
                        } else {
                            Label(LocalizedStringKey("Pin"), systemImage: "pin")
                        }
                    }
                    
                    // Privacy toggle button
                    Button(action: {
                        Task {
                            do {
                                let newPrivacyStatus = try await hproseInstance.toggleTweetPrivacy(tweetId: tweet.mid)
                                await MainActor.run {
                                    // Update the tweet's privacy status locally
                                    tweet.isPrivate = newPrivacyStatus
                                    
                                    // Update Core Data cache with the new privacy status
                                    // Cache under the tweet's authorId, not appUser.mid
                                    TweetCacheManager.shared.saveTweet(tweet, userId: tweet.authorId)
                                    
                                    // Send notification to update tweet list views
                                    // Send tweetId for removal (handles both private->public and public->private)
                                    NotificationCenter.default.post(
                                        name: .tweetPrivacyChanged,
                                        object: nil,
                                        userInfo: [
                                            "tweetId": tweet.mid
                                        ]
                                    )
                                    
                                    // If tweet became public, also send it as a new tweet to add it back
                                    if !newPrivacyStatus {
                                        NotificationCenter.default.post(
                                            name: .newTweetCreated,
                                            object: nil,
                                            userInfo: [
                                                "tweet": tweet
                                            ]
                                        )
                                    }
                                    
                                    // Send notification for global toast
                                    let message = newPrivacyStatus ? NSLocalizedString("Tweet set to private", comment: "Toast message when tweet is set to private") : NSLocalizedString("Tweet set to public", comment: "Toast message when tweet is set to public")
                                    NotificationCenter.default.post(
                                        name: .tweetPrivacyUpdated,
                                        object: nil,
                                        userInfo: [
                                            "message": message,
                                            "type": "success"
                                        ]
                                    )
                                }
                            } catch {
                                await MainActor.run {
                                    print("[TweetMenu] Privacy update failed: \(error.localizedDescription)")
                                    
                                    // Send notification for global toast
                                    let message = NSLocalizedString("Failed to update privacy setting", comment: "Error message when privacy toggle fails")
                                    NotificationCenter.default.post(
                                        name: .tweetPrivacyUpdated,
                                        object: nil,
                                        userInfo: [
                                            "message": message,
                                            "type": "error"
                                        ]
                                    )
                                }
                            }
                        }
                    }) {
                        if tweet.isPrivate == true {
                            Label(LocalizedStringKey("Make Public"), systemImage: "globe")
                        } else {
                            Label(LocalizedStringKey("Make Private"), systemImage: "lock")
                        }
                    }
                }
                if showDeleteButton {
                    Button(role: .destructive) {
                        if let onDeleteTap {
                            onDeleteTap {
                                Task { try? await deleteTweet(tweet) }
                            }
                        } else {
                            showDeleteConfirmation = true
                        }
                    } label: {
                        Label("Delete", systemImage: "trash")
                    }
                }
            } label: {
                Image(systemName: "ellipsis")
                    .foregroundColor(isPressed ? .primary : .secondary)
                    .font(.system(size: 16, weight: .medium))
                    .frame(width: 44, height: 24, alignment: .topLeading)
                    .contentShape(Rectangle())
                    .background(
                        RoundedRectangle(cornerRadius: 8)
                            .fill(isPressed ? Color.secondary.opacity(0.2) : Color.clear)
                    )
                    // IMPROVED: Expand touch area using background (doesn't affect layout)
                    .background(
                        Color.clear
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    )
                    .scaleEffect(isPressed ? 0.95 : 1.0)
                    .animation(.easeInOut(duration: 0.1), value: isPressed)
                    .accessibilityLabel("Tweet options")
                    .accessibilityHint("Double tap to open tweet menu")
            }
                .buttonStyle(.plain)
            } else {
                ImmediateMenuButtonView(actions: immediateActions)
                    .frame(width: 44, height: 44)
                    .accessibilityLabel("Tweet options")
                    .accessibilityHint("Double tap to open tweet menu")
            }
        }
        .appSheet(isPresented: $showFilterSheet) {
            ContentFilterView(tweet: tweet)
        }
        .appSheet(isPresented: $showReportSheet) {
            ReportTweetView(tweet: tweet)
        }
        .appSheet(isPresented: $showAdminEditSheet) {
            AdminTweetContentEditSheet(tweet: editTweet ?? tweet)
                .environmentObject(hproseInstance)
        }
        .alert(
            NSLocalizedString("Delete Tweet?", comment: "Delete tweet confirmation title"),
            isPresented: $showDeleteConfirmation
        ) {
            Button(NSLocalizedString("Delete Tweet", comment: "Confirm tweet deletion"), role: .destructive) {
                Task { try? await deleteTweet(tweet) }
            }
            Button(NSLocalizedString("Cancel", comment: "Cancel tweet deletion"), role: .cancel) { }
        } message: {
            Text(
                NSLocalizedString(
                    "This tweet will be permanently deleted. This action cannot be undone.",
                    comment: "Delete tweet confirmation message"
                )
            )
        }
    }
    
    private func deleteTweet(_ tweet: Tweet) async throws {
        guard requireAuthenticatedForWrite() else { return }
        print("DEBUG: [TweetItemHeaderView] Starting tweet deletion for: \(tweet.mid)")
        
        // Post notification for optimistic UI update
        NotificationCenter.default.post(
            name: .tweetDeleted,
            object: nil,
            userInfo: ["tweetId": tweet.mid]
        )
        print("DEBUG: [TweetItemHeaderView] Posted .tweetDeleted notification for: \(tweet.mid)")
        
        // Attempt actual deletion
        do {
            let tweetId = try await hproseInstance.deleteTweet(tweet.mid, tweetAuthorId: tweet.authorId)
            print("DEBUG: [TweetItemHeaderView] Successfully deleted tweet: \(tweetId)")

            // Note: tweetCount is updated by refreshAppUserFromServer() inside deleteTweet().
            // Note: for a retweet/quote, deleteTweet() also decrements the original tweet's
            // retweetCount — every delete path shares that logic.
        } catch {
            print("DEBUG: [TweetItemHeaderView] Tweet deletion failed for \(tweet.mid): \(error)")

            // If deletion fails, post restoration notification
            TweetDeletionRegistry.shared.unmarkDeleted(tweet.mid)
            NotificationCenter.default.post(
                name: .tweetRestored,
                object: nil,
                userInfo: ["tweetId": tweet.mid]
            )
            await MainActor.run {
                NotificationCenter.default.post(
                    name: .tweetDeleteFailed,
                    object: nil,
                    userInfo: ["error": String(
                        format: NSLocalizedString("Failed to delete tweet: %@", comment: ""),
                        ErrorMessageHelper.userFriendlyMessage(from: error)
                    )]
                )
            }
        }
    }

    private func requireAuthenticatedForWrite() -> Bool {
        guard appUser.isGuest else { return true }
        onShowLogin?()
        return false
    }
    
    /// Truncates a tweet ID to show first 8 and last 4 characters with ellipsis in the middle
    private func truncatedTweetId(_ id: String) -> String {
        guard id.count > 12 else { return id }
        
        let prefix = String(id.prefix(8))
        let suffix = String(id.suffix(4))
        return "\(prefix)...\(suffix)"
    }
}

/// Separate view to observe User singleton changes
private struct AuthorNameView: View {
    let author: User?
    let timeDifference: String
    
    var body: some View {
        Group {
            if let user = author {
                ObservedAuthorNameView(user: user, timeDifference: timeDifference)
            } else {
                headerText(
                    name: "No one",
                    username: NSLocalizedString("username", comment: "Default username"),
                    timeDifference: timeDifference
                )
            }
        }
    }

    private func headerText(name: String, username: String, timeDifference: String) -> Text {
        Text(name)
            .font(.headline)
            .foregroundColor(.themeText)
        + Text(" @\(username) • \(timeDifference)")
            .font(.subheadline)
            .foregroundColor(.themeSecondaryText)
    }
}

/// Observes the User singleton to refresh when username/name updates
private struct ObservedAuthorNameView: View {
    @ObservedObject var user: User
    let timeDifference: String
    
    var body: some View {
        Text(user.name ?? NSLocalizedString("No one", comment: ""))
            .font(.headline)
            .foregroundColor(.themeText)
        + Text(" @\(user.username ?? NSLocalizedString("username", comment: "Default username")) • \(timeDifference)")
            .font(.subheadline)
            .foregroundColor(.themeSecondaryText)
    }
}

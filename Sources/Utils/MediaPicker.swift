import SwiftUI
import PhotosUI
import AVFoundation
import UniformTypeIdentifiers

@available(iOS 16.0, *)
struct PickedVideoFile: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { received in
            let temporaryURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("\(UUID().uuidString)-\(received.file.lastPathComponent)")
            try FileManager.default.copyItem(at: received.file, to: temporaryURL)
            return PickedVideoFile(url: temporaryURL)
        }
    }
}

@available(iOS 16.0, *)
struct MediaPicker: View {
    @Binding var selectedItems: [PhotosPickerItem]
    @Binding var selectedImages: [UIImage]
    @Binding var selectedVideos: [URL]
    @Binding var showCamera: Bool
    @Binding var error: Error?
    
    let maxSelectionCount: Int
    let supportedTypes: [UTType]
    let onItemAdded: (() -> Void)?
    let onItemRemoved: (() -> Void)?
    
    init(
        selectedItems: Binding<[PhotosPickerItem]>,
        selectedImages: Binding<[UIImage]> = .constant([]),
        selectedVideos: Binding<[URL]> = .constant([]),
        showCamera: Binding<Bool>,
        error: Binding<Error?> = .constant(nil),
        maxSelectionCount: Int = 20,
        supportedTypes: [UTType] = [.image, .movie],
        onItemAdded: (() -> Void)? = nil,
        onItemRemoved: (() -> Void)? = nil
    ) {
        self._selectedItems = selectedItems
        self._selectedImages = selectedImages
        self._selectedVideos = selectedVideos
        self._showCamera = showCamera
        self._error = error
        self.maxSelectionCount = maxSelectionCount
        self.supportedTypes = supportedTypes
        self.onItemAdded = onItemAdded
        self.onItemRemoved = onItemRemoved
    }
    
    var body: some View {
        HStack(spacing: 16) {
            // PhotosPicker
            // .current hands over the original file instead of letting Photos
            // re-encode it (HEVC video -> H.264), which took seconds for a long
            // video; uploads normalize videos and convert HEIC/RAW photos
            // themselves. photoLibrary gives items an itemIdentifier, so the
            // editor can take a video's thumbnail from Photos.
            PhotosPicker(
                selection: $selectedItems,
                maxSelectionCount: maxSelectionCount,
                matching: .any(of: [.images, .videos]),
                preferredItemEncoding: .current,
                photoLibrary: .shared()
            ) {
                Image(systemName: "photo")
                    .foregroundColor(.blue)
                    .font(.system(size: 20))
            }
            .onChange(of: selectedItems) { oldItems, newItems in
                // Check for oversized files and remove them from selection
                Task {
                    await filterOversizedFiles(from: newItems)
                }
                onItemAdded?()
            }
            
            // Camera button (show if images or videos are supported)
            #if !targetEnvironment(macCatalyst)
            // UIKit's camera picker is not supported on Mac. PhotosPicker above
            // remains the attachment entry point for desktop photos and videos.
            if supportedTypes.contains(.image) || supportedTypes.contains(.movie) {
                Button(action: {
                    showCamera = true
                }) {
                    Image(systemName: "camera")
                        .foregroundColor(.blue)
                        .font(.system(size: 20))
                }
            }
            #endif
        }
    }
    
    private func filterOversizedFiles(from items: [PhotosPickerItem]) async {
        let maxFileSize = Constants.MAX_FILE_SIZE
        var validItems: [PhotosPickerItem] = []
        
        for item in items {
            do {
                let typeIdentifier = item.supportedContentTypes.first?.identifier ?? "public.image"
                let isVideo = item.supportedContentTypes.contains { type in
                    type.conforms(to: .movie) || type.conforms(to: .video)
                }

                // Videos are normalized before upload, so the original file size should not
                // block selection or delay the editor preview.
                if isVideo {
                    validItems.append(item)
                    continue
                }

                if let data = try await item.loadTransferable(type: Data.self), data.count > maxFileSize {
                    let fileType = getFileTypeDescription(from: typeIdentifier)
                    let fileSizeMB = Double(data.count) / (1024 * 1024)
                    let maxSizeMB = Double(maxFileSize) / (1024 * 1024)

                    // Show error message
                    let errorMessage = NSError(
                        domain: "FileProcessing",
                        code: -1,
                        userInfo: [
                            NSLocalizedDescriptionKey: String(format: NSLocalizedString("%@ file is too large (%.1fMB). Maximum allowed size is %.0fMB.", comment: "File size error message"), fileType, fileSizeMB, maxSizeMB)
                        ]
                    )
                    await MainActor.run {
                        NotificationCenter.default.post(name: .errorOccurred, object: errorMessage)
                    }
                    continue // Skip this oversized file
                }
                
                // Add valid items (all file types under size limit)
                validItems.append(item)
                
            } catch {
                print("DEBUG: Error checking file size: \(error)")
                // If we can't check the size, allow the item (fallback)
                validItems.append(item)
            }
        }
        
        // Update selection to only include valid items
        if validItems.count != items.count {
            await MainActor.run {
                selectedItems = validItems
            }
        }
    }
    
    private func getFileTypeDescription(from typeIdentifier: String) -> String {
        if typeIdentifier.contains("movie") || typeIdentifier.contains("video") || 
           typeIdentifier.contains("mpeg") || typeIdentifier.contains("mp4") || 
           typeIdentifier.contains("mov") || typeIdentifier.contains("avi") || 
           typeIdentifier.contains("wmv") || typeIdentifier.contains("flv") || 
           typeIdentifier.contains("webm") {
            return NSLocalizedString("Video", comment: "")
        } else if typeIdentifier.contains("image") || typeIdentifier.contains("jpeg") || 
                  typeIdentifier.contains("png") || typeIdentifier.contains("gif") || 
                  typeIdentifier.contains("heic") || typeIdentifier.contains("heif") {
            return NSLocalizedString("Image", comment: "")
        } else if typeIdentifier.contains("audio") || typeIdentifier.contains("mp3") || 
                  typeIdentifier.contains("wav") || typeIdentifier.contains("m4a") {
            return NSLocalizedString("Audio", comment: "")
        } else if typeIdentifier.contains("pdf") {
            return "PDF"
        } else if typeIdentifier.contains("zip") {
            return "ZIP"
        } else if typeIdentifier.contains("doc") || typeIdentifier.contains("word") {
            return NSLocalizedString("Document", comment: "")
        } else {
            return NSLocalizedString("File", comment: "")
        }
    }
}

// Helper struct to maintain stable order for PhotosPicker items
struct IndexedPhotosPickerItem: Identifiable {
    // Use itemIdentifier as the stable ID to prevent re-rendering on text changes
    var id: String {
        return item.itemIdentifier ?? "\(originalIndex)"
    }
    let item: PhotosPickerItem
    let originalIndex: Int
}

@available(iOS 16.0, *)
struct MediaPreviewGrid: View {
    let selectedItems: [PhotosPickerItem]
    let selectedImages: [UIImage]
    let selectedVideos: [URL]
    let onRemoveItem: (Int) -> Void
    let onRemoveImage: (Int) -> Void
    let onRemoveVideo: (Int) -> Void
    
    init(
        selectedItems: [PhotosPickerItem],
        selectedImages: [UIImage] = [],
        selectedVideos: [URL] = [],
        onRemoveItem: @escaping (Int) -> Void,
        onRemoveImage: @escaping (Int) -> Void,
        onRemoveVideo: @escaping (Int) -> Void
    ) {
        self.selectedItems = selectedItems
        self.selectedImages = selectedImages
        self.selectedVideos = selectedVideos
        self.onRemoveItem = onRemoveItem
        self.onRemoveImage = onRemoveImage
        self.onRemoveVideo = onRemoveVideo
    }
    
    // Create indexed items that maintain their original position
    private var indexedItems: [IndexedPhotosPickerItem] {
        selectedItems.enumerated().map { index, item in
            IndexedPhotosPickerItem(item: item, originalIndex: index)
        }
    }
    
    var body: some View {
        if !selectedImages.isEmpty || !selectedItems.isEmpty || !selectedVideos.isEmpty {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 4), spacing: 8) {
                // Camera images - find index dynamically when removing
                ForEach(Array(selectedImages.enumerated()), id: \.offset) { enumerated in
                    let index = enumerated.offset
                    let image = enumerated.element
                    MediaPreviewItem(
                        image: image,
                        onRemove: {
                            // Find the current index of this image in the array
                            let currentImages = selectedImages
                            if let currentIndex = currentImages.firstIndex(where: { $0 === image }) {
                                onRemoveImage(currentIndex)
                            } else {
                                onRemoveImage(index)
                            }
                        }
                    )
                    .id("image_\(ObjectIdentifier(image).debugDescription)_\(selectedImages.count)")
                }
                
                // Camera videos - find index dynamically when removing
                ForEach(Array(selectedVideos.enumerated()), id: \.offset) { enumerated in
                    let index = enumerated.offset
                    let videoURL = enumerated.element
                    MediaPreviewItem(
                        videoURL: videoURL,
                        onRemove: {
                            // Find the current index of this video in the array
                            let currentVideos = selectedVideos
                            if let currentIndex = currentVideos.firstIndex(where: { $0.path == videoURL.path }) {
                                onRemoveVideo(currentIndex)
                            } else {
                                onRemoveVideo(index)
                            }
                        }
                    )
                    .id("video_\(videoURL.path)_\(selectedVideos.count)")
                }
                
                // PhotosPicker items - use indices with count-based ID to force view recreation
                ForEach(selectedItems.indices, id: \.self) { index in
                    let item = selectedItems[index]
                    MediaPreviewItem(
                        item: item,
                        onRemove: {
                            if index < selectedItems.count {
                                if let itemId = item.itemIdentifier {
                                    ThumbnailView.clearCacheForItem(itemId)
                                }
                                onRemoveItem(index)
                            }
                        }
                    )
                    // Include both index and count in ID - when count changes, all views are recreated
                    .id("item_\(index)_count_\(selectedItems.count)")
                }
            }
        }
    }
}

@available(iOS 16.0, *)
struct MediaPreviewItem: View {
    let image: UIImage?
    let videoURL: URL?
    let item: PhotosPickerItem?
    let attachment: (media: MimeiFileType, baseUrl: URL)?
    let document: DocumentFile?
    let onRemove: () -> Void

    init(image: UIImage, onRemove: @escaping () -> Void) {
        self.image = image
        self.videoURL = nil
        self.item = nil
        self.attachment = nil
        self.document = nil
        self.onRemove = onRemove
    }

    init(videoURL: URL, onRemove: @escaping () -> Void) {
        self.image = nil
        self.videoURL = videoURL
        self.item = nil
        self.attachment = nil
        self.document = nil
        self.onRemove = onRemove
    }

    init(item: PhotosPickerItem, onRemove: @escaping () -> Void) {
        self.image = nil
        self.videoURL = nil
        self.item = item
        self.attachment = nil
        self.document = nil
        self.onRemove = onRemove
    }

    /// An attachment already on a tweet, shown while editing that tweet.
    init(attachment: MimeiFileType, baseUrl: URL, onRemove: @escaping () -> Void) {
        self.image = nil
        self.videoURL = nil
        self.item = nil
        self.attachment = (attachment, baseUrl)
        self.document = nil
        self.onRemove = onRemove
    }

    /// A picked document, shown in the tweet edit sheet's single attachment grid.
    init(document: DocumentFile, onRemove: @escaping () -> Void) {
        self.image = nil
        self.videoURL = nil
        self.item = nil
        self.attachment = nil
        self.document = document
        self.onRemove = onRemove
    }

    var body: some View {
        Group {
            if let image = image {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: 60, height: 60)
                    .clipped()
                    .cornerRadius(8)
            } else if let videoURL = videoURL {
                VideoThumbnailView(videoURL: videoURL)
                    .frame(width: 60, height: 60)
                    .cornerRadius(8)
            } else if let item = item {
                ThumbnailView(item: item)
                    .frame(width: 60, height: 60)
                    .cornerRadius(8)
            } else if let attachment = attachment {
                PublishedAttachmentThumbnail(attachment: attachment.media, baseUrl: attachment.baseUrl)
                    .frame(width: 60, height: 60)
                    .cornerRadius(8)
            } else if let document = document {
                AttachmentLabelThumbnail(symbolName: "doc.fill", fileName: document.fileName)
                    .frame(width: 60, height: 60)
                    .cornerRadius(8)
            }
        }
        .frame(width: 60, height: 60)
        .overlay(alignment: .topTrailing) {
            Button(action: onRemove) {
                ZStack {
                    Circle()
                        .fill(Color.black.opacity(0.7))
                        .frame(width: 22, height: 22)
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(.white)
                }
            }
            .buttonStyle(PlainButtonStyle())
            .contentShape(Circle())
            .frame(width: 30, height: 30)
            .offset(x: 2, y: -2)
        }
    }
}

/// Images and video posters come from the caches the feed fills; other media shows
/// its kind and file name.
private struct PublishedAttachmentThumbnail: View {
    let attachment: MimeiFileType
    let baseUrl: URL
    @State private var image: UIImage?

    private var isVideo: Bool { attachment.type == .video || attachment.type == .hls_video }

    private var symbolName: String {
        switch attachment.type {
        case .image: return "photo"
        case .video, .hls_video: return "video.fill"
        case .audio: return "waveform"
        default: return "doc.fill"
        }
    }

    var body: some View {
        ZStack {
            Color.gray.opacity(0.2)
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                if isVideo {
                    Image(systemName: "play.circle.fill")
                        .font(.system(size: 20))
                        .foregroundStyle(.white, .black.opacity(0.5))
                }
            } else {
                AttachmentLabelThumbnail(
                    symbolName: symbolName,
                    fileName: attachment.type == .image ? nil : attachment.fileName
                )
            }
        }
        .clipped()
        .task(id: attachment.mid) {
            guard let url = attachment.getUrl(baseUrl) else { return }
            if attachment.type == .image {
                image = await ImageCacheManager.shared.loadAndCacheImage(from: url, for: attachment)
            } else if isVideo {
                // The feed's poster for this video; if none is cached yet, request
                // one and pick it up from the notification below.
                image = SharedAssetCache.shared.cachedThumbnail(for: attachment.mid)
                if image == nil {
                    SharedAssetCache.shared.preloadPoster(for: url, mediaID: attachment.mid, mediaType: attachment.type)
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .videoThumbnailCached)) { notification in
            guard isVideo, notification.userInfo?["mediaID"] as? String == attachment.mid else { return }
            image = SharedAssetCache.shared.cachedThumbnail(for: attachment.mid)
        }
    }
}

/// A symbol and file name, for attachments without a picture.
private struct AttachmentLabelThumbnail: View {
    let symbolName: String
    let fileName: String?

    var body: some View {
        ZStack {
            Color.gray.opacity(0.2)
            VStack(spacing: 2) {
                Image(systemName: symbolName)
                    .foregroundColor(.gray)
                    .font(.system(size: 16))
                if let fileName {
                    Text(fileName)
                        .font(.system(size: 9))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .padding(.horizontal, 2)
                }
            }
        }
    }
}

@available(iOS 16.0, *)
struct MediaUploadHelper {
    typealias ItemData = HproseInstance.PendingTweetUpload.ItemData

    /// Prepares every selection, grouped by source. The per-attachment helpers below
    /// let the tweet edit sheet prepare attachments in the order the user arranged.
    static func prepareItemData(
        selectedItems: [PhotosPickerItem],
        selectedImages: [UIImage],
        selectedVideos: [URL] = [],
        selectedDocuments: [DocumentFile] = []
    ) async throws -> [ItemData] {
        var prepared: [ItemData] = []
        for item in selectedItems {
            if let data = try await itemData(for: item) { prepared.append(data) }
        }
        prepared += selectedImages.compactMap { itemData(forCameraImage: $0) }
        for videoURL in selectedVideos {
            prepared.append(try itemData(forCameraVideo: videoURL))
        }
        prepared += selectedDocuments.map { itemData(for: $0) }
        return prepared
    }

    /// A PhotosPicker image or video; nil when the picker hands back no data.
    static func itemData(for item: PhotosPickerItem) async throws -> ItemData? {
        // A video is taken as a file and staged on disk, never loaded into memory.
        // The first content type decides, as for typeIdentifier below.
        if let movieType = item.supportedContentTypes.first, movieType.conforms(to: .movie) {
            guard let picked = try await item.loadTransferable(type: PickedVideoFile.self) else { return nil }
            let filename = "\(Int(Date().timeIntervalSince1970))_\(UUID().uuidString).\(getFileExtension(for: movieType.identifier))"
            return try stageVideo(at: picked.url, moving: true, typeIdentifier: movieType.identifier,
                                  fileName: filename, identifier: item.itemIdentifier ?? UUID().uuidString)
        }
        do {
            guard var data = try await item.loadTransferable(type: Data.self) else { return nil }
            print("DEBUG: Successfully loaded media data: \(data.count) bytes")

            // Get the type identifier and determine file extension
            var typeIdentifier = item.supportedContentTypes.first?.identifier ?? "public.image"

            // HEIC/HEIF, the iPhone photo format, and RAW (ProRAW DNG, which the
            // picker hands over unconverted) cannot be shown by Chrome, Edge or
            // Firefox. Post them as JPEG at 80%, as camera shots below are, and
            // as TweetWeb and Android post HEIC.
            if let type = UTType(typeIdentifier),
               type.conforms(to: .heic) || type.conforms(to: .heif) || type.conforms(to: .rawImage) {
                let heic = data
                guard let jpeg = await Task.detached(operation: {
                    UIImage(data: heic)?.jpegData(compressionQuality: 0.8)
                }).value else {
                    throw NSError(domain: "MediaUpload", code: -1, userInfo: [
                        NSLocalizedDescriptionKey: NSLocalizedString(
                            "Could not convert this photo to JPEG.",
                            comment: "HEIC photo could not be re-encoded for upload"
                        )
                    ])
                }
                print("📎 [MediaUpload] HEIC \(data.count) bytes -> JPEG \(jpeg.count) bytes")
                data = jpeg
                typeIdentifier = UTType.jpeg.identifier
            }
            let fileExtension = getFileExtension(for: typeIdentifier)
            print("📎 [MediaUpload] Prepared picker item: typeIdentifier=\(typeIdentifier), extension=\(fileExtension), size=\(data.count) bytes")

            // Create a unique filename with timestamp
            let timestamp = Int(Date().timeIntervalSince1970)
            let filename = "\(timestamp)_\(UUID().uuidString).\(fileExtension)"

            return ItemData(
                identifier: item.itemIdentifier ?? UUID().uuidString,
                typeIdentifier: typeIdentifier,
                data: data,
                fileName: filename,
                noResample: false
            )
        } catch {
            print("DEBUG: Error loading media data: \(error)")
            throw error
        }
    }

    /// A camera photo; nil when its dimensions are invalid or it cannot be encoded.
    static func itemData(forCameraImage image: UIImage) -> ItemData? {
        // Validate image dimensions before processing
        let imageSize = image.size
        guard imageSize.width.isFinite, imageSize.height.isFinite,
              imageSize.width > 0, imageSize.height > 0,
              imageSize.width < 50000, imageSize.height < 50000 else {
            print("DEBUG: Skipping invalid camera image with dimensions: \(imageSize)")
            return nil
        }
        guard let imageData = image.jpegData(compressionQuality: 0.8) else { return nil }
        let timestamp = Int(Date().timeIntervalSince1970)
        let filename = "\(timestamp)_\(UUID().uuidString).jpg"
        return ItemData(
            identifier: UUID().uuidString,
            typeIdentifier: "image/jpeg",
            data: imageData,
            fileName: filename,
            noResample: false
        )
    }

    /// A camera video.
    static func itemData(forCameraVideo videoURL: URL) throws -> ItemData {
        // Copied, not moved: the editor still shows the recording from `videoURL`.
        let filename = "\(Int(Date().timeIntervalSince1970))_\(UUID().uuidString).mov"
        return try stageVideo(at: videoURL, moving: false, typeIdentifier: "video/quicktime",
                              fileName: filename, identifier: UUID().uuidString)
    }

    /// Puts a video file in the upload staging folder; the upload takes it from
    /// there when it is first saved (`TweetUploadManager.savePendingUpload`).
    private static func stageVideo(at url: URL, moving: Bool, typeIdentifier: String,
                                   fileName: String, identifier: String) throws -> ItemData {
        let directory = TweetUploadManager.stagingDirectory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let staged = directory.appendingPathComponent(fileName)
        if moving {
            try FileManager.default.moveItem(at: url, to: staged)
        } else {
            try FileManager.default.copyItem(at: url, to: staged)
        }
        let size = (try FileManager.default.attributesOfItem(atPath: staged.path)[.size] as? Int64) ?? 0
        print("📎 [MediaUpload] Staged video: typeIdentifier=\(typeIdentifier), size=\(size) bytes")
        return ItemData(identifier: identifier, typeIdentifier: typeIdentifier, data: Data(),
                        videoFile: fileName, fileName: fileName, noResample: false, fileSize: size)
    }

    /// A document file (PDF, Word, Excel, etc.).
    static func itemData(for document: DocumentFile) -> ItemData {
        print("DEBUG: Processing document: \(document.fileName), size: \(document.fileSize) bytes")
        return ItemData(
            identifier: document.id.uuidString,
            typeIdentifier: getTypeIdentifier(for: document.mediaType),
            data: document.data,
            fileName: document.fileName,
            noResample: true  // Don't resample document files
        )
    }
    
    private static func getTypeIdentifier(for mediaType: MediaType) -> String {
        switch mediaType {
        case .pdf:
            return "application/pdf"
        case .word:
            return "application/vnd.openxmlformats-officedocument.wordprocessingml.document"
        case .excel:
            return "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
        case .ppt:
            return "application/vnd.openxmlformats-officedocument.presentationml.presentation"
        case .zip:
            return "application/zip"
        case .txt:
            return "text/plain"
        case .html:
            return "text/html"
        default:
            return "application/octet-stream"
        }
    }
    
    private static func getFileExtension(for typeIdentifier: String) -> String {
        let lowercased = typeIdentifier.lowercased()
        
        // Images
        if lowercased.contains("jpeg") || lowercased.contains("jpg") {
            return "jpg"
        } else if lowercased.contains("png") {
            return "png"
        } else if lowercased.contains("gif") {
            return "gif"
        } else if lowercased.contains("heic") || lowercased.contains("heif") {
            return "heic"
        }
        // Videos - check for specific video formats first (before generic "movie"/"video")
        else if lowercased.contains("mpeg-4") || lowercased.contains("mpeg4") || lowercased.contains("mp4") {
            return "mp4"
        } else if lowercased.contains("quicktime") || lowercased.contains("mov") {
            return "mov"
        } else if lowercased.contains("m4v") {
            return "m4v"
        } else if lowercased.contains("mkv") {
            return "mkv"
        } else if lowercased.contains("avi") {
            return "avi"
        } else if lowercased.contains("webm") {
            return "webm"
        }
        // Videos - check for generic video/movie typeIdentifiers
        else if lowercased.contains("movie") || lowercased.contains("video") {
            // Default to mp4 for generic video formats
            return "mp4"
        } else if lowercased.contains("mov") {
            return "mov"
        } else if lowercased.contains("m4v") {
            return "m4v"
        } else if lowercased.contains("mkv") {
            return "mkv"
        } else {
            return "file"
        }
    }
    
    static func validateContent(
        content: String,
        selectedItems: [PhotosPickerItem],
        selectedImages: [UIImage],
        selectedVideos: [URL] = [],
        selectedDocuments: [DocumentFile] = []
    ) -> Bool {
        let trimmedContent = content.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmedContent.isEmpty || !selectedItems.isEmpty || !selectedImages.isEmpty || !selectedVideos.isEmpty || !selectedDocuments.isEmpty
    }
    
    private static func getFileTypeDescription(from typeIdentifier: String) -> String {
        if typeIdentifier.contains("movie") || typeIdentifier.contains("video") || 
           typeIdentifier.contains("mpeg") || typeIdentifier.contains("mp4") || 
           typeIdentifier.contains("mov") || typeIdentifier.contains("avi") || 
           typeIdentifier.contains("wmv") || typeIdentifier.contains("flv") || 
           typeIdentifier.contains("webm") {
            return NSLocalizedString("Video", comment: "")
        } else if typeIdentifier.contains("image") || typeIdentifier.contains("jpeg") || 
                  typeIdentifier.contains("png") || typeIdentifier.contains("gif") || 
                  typeIdentifier.contains("heic") || typeIdentifier.contains("heif") {
            return NSLocalizedString("Image", comment: "")
        } else if typeIdentifier.contains("audio") || typeIdentifier.contains("mp3") || 
                  typeIdentifier.contains("wav") || typeIdentifier.contains("m4a") {
            return NSLocalizedString("Audio", comment: "")
        } else if typeIdentifier.contains("pdf") {
            return "PDF"
        } else if typeIdentifier.contains("zip") {
            return "ZIP"
        } else if typeIdentifier.contains("doc") || typeIdentifier.contains("word") {
            return NSLocalizedString("Document", comment: "")
        } else {
            return NSLocalizedString("File", comment: "")
        }
    }
}

@available(iOS 16.0, *)
struct VideoThumbnailView: View {
    let videoURL: URL
    @State private var thumbnail: UIImage?
    @State private var isLoading = true
    @State private var hasError = false

    // Thread-safe static cache to avoid regenerating thumbnails for the same video
    private nonisolated(unsafe) static var thumbnailCache: [String: UIImage] = [:]
    private static let cacheQueue = DispatchQueue(label: "com.tweet.videothumbnailcache", attributes: .concurrent)
    
    // Thread-safe cache access methods
    private static func getCachedThumbnail(forKey key: String) -> UIImage? {
        return cacheQueue.sync {
            return thumbnailCache[key]
        }
    }
    
    private static func setCachedThumbnail(_ image: UIImage, forKey key: String) {
        cacheQueue.async(flags: .barrier) {
            thumbnailCache[key] = image
        }
    }
    
    var body: some View {
        Group {
            if let thumbnail = thumbnail {
                Image(uiImage: thumbnail)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else if isLoading {
                // Show loading indicator
                Rectangle()
                    .fill(Color.gray.opacity(0.2))
                    .overlay(
                        ProgressView()
                            .progressViewStyle(CircularProgressViewStyle())
                            .scaleEffect(0.8)
                    )
            } else if hasError {
                // Show error state with video icon
                Rectangle()
                    .fill(Color.gray.opacity(0.3))
                    .overlay(
                        VStack(spacing: 4) {
                            Image(systemName: "video.fill")
                                .foregroundColor(.gray)
                                .font(.system(size: 16))
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundColor(.orange)
                                .font(.system(size: 8))
                        }
                    )
            } else {
                // Fallback state
                Rectangle()
                    .fill(Color.gray.opacity(0.3))
                    .overlay(
                        Image(systemName: "video.fill")
                            .foregroundColor(.gray)
                            .font(.system(size: 16))
                    )
            }
        }
        .task(id: videoURL.path) {
            generateThumbnail()
        }
    }
    
    private func generateThumbnail() {
        let videoPath = videoURL.path
        print("DEBUG: [VideoThumbnailView] Starting thumbnail generation for: \(videoURL.lastPathComponent)")
        
        // Check cache first (thread-safe)
        if let cachedThumbnail = Self.getCachedThumbnail(forKey: videoPath) {
            print("DEBUG: [VideoThumbnailView] Using cached thumbnail for: \(videoURL.lastPathComponent)")
            self.thumbnail = cachedThumbnail
            self.isLoading = false
            return
        }
        
        Task {
            // Check if file exists and is accessible
            guard FileManager.default.fileExists(atPath: videoURL.path) else {
                print("DEBUG: [VideoThumbnailView] Video file does not exist at path: \(videoURL.path)")
                await MainActor.run {
                    self.isLoading = false
                    self.hasError = true
                }
                return
            }
            
            let asset = AVURLAsset(url: videoURL)
            print("DEBUG: [VideoThumbnailView] Created AVURLAsset for: \(videoURL.lastPathComponent)")
            
            // NOTE: Removed isPlayable check - trust the app and data
            
            let imageGenerator = AVAssetImageGenerator(asset: asset)
            imageGenerator.appliesPreferredTrackTransform = true
            imageGenerator.maximumSize = CGSize(width: 120, height: 120)
            // Allow some tolerance to find nearby keyframes instead of requiring exact time
            // This prevents falling back to 1.0s when earlier positions don't have exact frames
            imageGenerator.requestedTimeToleranceBefore = CMTime(seconds: 0.5, preferredTimescale: 600)
            imageGenerator.requestedTimeToleranceAfter = CMTime(seconds: 0.5, preferredTimescale: 600)
            
            print("DEBUG: [VideoThumbnailView] Attempting to generate thumbnail at CMTime.zero")
            
            // Try different time positions if zero fails
            let timePositions: [CMTime] = [
                CMTime.zero,
                CMTime(seconds: 0.1, preferredTimescale: 600),
                CMTime(seconds: 0.5, preferredTimescale: 600),
                CMTime(seconds: 1.0, preferredTimescale: 600)
            ]
            
            var thumbnailGenerated = false
            
            for timePosition in timePositions {
                do {
                    let cgImage = try await imageGenerator.image(at: timePosition).image
                    let uiImage = UIImage(cgImage: cgImage)
                    
                    // Validate image dimensions before using
                    let imageSize = uiImage.size
                    guard imageSize.width.isFinite, imageSize.height.isFinite,
                          imageSize.width > 0, imageSize.height > 0,
                          imageSize.width < 10000, imageSize.height < 10000 else {
                        print("DEBUG: [VideoThumbnailView] Invalid thumbnail dimensions: \(imageSize), trying next time position")
                        continue // Try next time position instead of failing
                    }
                    
                    print("DEBUG: [VideoThumbnailView] Successfully generated thumbnail at time: \(timePosition.seconds) with size: \(imageSize)")
                    
                    await MainActor.run {
                        self.thumbnail = uiImage
                        self.isLoading = false
                        self.hasError = false
                        
                        // Cache the generated thumbnail (thread-safe)
                        Self.setCachedThumbnail(uiImage, forKey: videoPath)
                        print("DEBUG: [VideoThumbnailView] Thumbnail cached for: \(videoURL.lastPathComponent)")
                    }
                    thumbnailGenerated = true
                    break
                } catch {
                    print("DEBUG: [VideoThumbnailView] Failed to generate thumbnail at time \(timePosition.seconds): \(error)")
                    continue
                }
            }
            
            if !thumbnailGenerated {
                print("DEBUG: [VideoThumbnailView] Failed to generate thumbnail at any time position, using placeholder")
                await MainActor.run {
                    self.thumbnail = generatePlaceholderVideoThumbnail()
                    self.isLoading = false
                    self.hasError = false // Don't show error state since we have a placeholder
                    
                    // Cache the placeholder (thread-safe)
                    if let placeholderThumbnail = self.thumbnail {
                        Self.setCachedThumbnail(placeholderThumbnail, forKey: videoPath)
                    }
                }
            }
        }
    }

    private func generatePlaceholderVideoThumbnail() -> UIImage {
        let size = CGSize(width: 120, height: 120)
        let renderer = UIGraphicsImageRenderer(size: size)

        return renderer.image { context in
            // Fill with a neutral background
            UIColor.systemGray5.setFill()
            context.fill(CGRect(origin: .zero, size: size))

            // Draw a simple video icon
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            let iconSize: CGFloat = 40

            // Draw rounded rectangle background
            let bgRect = CGRect(x: center.x - iconSize/2, y: center.y - iconSize/2,
                               width: iconSize, height: iconSize)
            let bgPath = UIBezierPath(roundedRect: bgRect, cornerRadius: 6)
            UIColor.systemGray4.setFill()
            bgPath.fill()

            // Draw play triangle
            let triangleSize: CGFloat = iconSize * 0.3
            let trianglePath = UIBezierPath()
            trianglePath.move(to: CGPoint(x: center.x - triangleSize * 0.3, y: center.y - triangleSize * 0.6))
            trianglePath.addLine(to: CGPoint(x: center.x - triangleSize * 0.3, y: center.y + triangleSize * 0.6))
            trianglePath.addLine(to: CGPoint(x: center.x + triangleSize * 0.7, y: center.y))
            trianglePath.close()

            UIColor.white.setFill()
            trianglePath.fill()
        }
    }
}

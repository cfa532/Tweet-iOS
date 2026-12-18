//
//  TweetUploadManager.swift
//  Tweet
//
//  Created on 2025/10/13.
//  Refactored from HproseInstance.swift to separate upload concerns
//

import Foundation
import AVFoundation
import UIKit

/// Nil at the call site preserves the embed; two empty IDs explicitly remove it.
struct TweetEmbedEdit: Codable, Sendable, Equatable {
    let tweetId: String
    let authorId: String
}

// MARK: - Video Conversion Status
struct VideoConversionStatus {
    let status: String
    let progress: Int
    let message: String?
    let cid: String?
}

enum UploadTimeout {
    // The pool retains a session per (URL, timeout). Use whole-minute size
    // bands so different file sizes can share clients, including their sums.
    // Allow one minute per started MiB through 5 MiB. The 100 MiB tier
    // also covers larger inputs without changing upload eligibility.
    static func attachment(bytes: Int64?) -> TimeInterval {
        let mib: Int64 = 1024 * 1024
        guard let bytes else { return 4 * 60 }
        switch bytes {
        case ...(5 * mib):    return max(1, ceil(Double(bytes) / Double(mib))) * 60
        case ...(20 * mib):   return 6 * 60
        case ...(50 * mib):   return 8 * 60
        default:              return 10 * 60
        }
    }

    static let json: TimeInterval = 60

    // Inherited by route lookup, session negotiation and every RPC in this
    // stage. The pool still has a finite set of timeout classes.
    @TaskLocal static var deadline: ContinuousClock.Instant?

    static func remaining(until limit: ContinuousClock.Instant) -> TimeInterval {
        let parts = ContinuousClock.now.duration(to: limit).components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }

    // Cancel only this stage, never the queue worker. Await its cleanup so a
    // late receipt cannot overwrite a newer checkpoint or race manual retry.
    @MainActor
    static func run<T: Sendable>(
        until limit: ContinuousClock.Instant?,
        operation: @escaping @MainActor @Sendable () async throws -> T
    ) async throws -> T {
        try Task.checkCancellation()
        guard let limit else { return try await operation() }
        guard ContinuousClock.now < limit else { throw URLError(.timedOut) }
        let work = Task { @MainActor in
            try await $deadline.withValue(limit) {
                try Task.checkCancellation()
                return try await operation()
            }
        }
        let timer = Task { @MainActor in
            do { try await Task.sleep(until: limit, clock: .continuous) } catch { return }
            work.cancel()
        }
        defer { timer.cancel() }
        do {
            return try await withTaskCancellationHandler {
                try await work.value
            } onCancel: {
                work.cancel()
            }
        } catch {
            try Task.checkCancellation()
            if ContinuousClock.now >= limit { throw URLError(.timedOut) }
            throw error
        }
    }
}

/// Main-actor upload coordinator for UI-owned tweet/user models and upload progress state.
@MainActor
final class TweetUploadManager {
    // Reference to parent HproseInstance for accessing shared properties
    weak var hproseInstance: HproseInstance?
    
    init(hproseInstance: HproseInstance) {
        self.hproseInstance = hproseInstance
    }

    // MARK: - Public Upload Methods
    
    /// Upload data to IPFS with appropriate media processing
    /// IPFS doesn't care about file types - they're all data blobs
    /// resolveWritableUrl() is called where needed (uploadRegularFile, video HLS operations)
    func uploadToIPFS(
        data: Data,
        typeIdentifier: String,
        fileName: String? = nil,
        referenceId: String? = nil,
        noResample: Bool = false,
        uploadUser: User? = nil,
        progressCallback: (@Sendable (String, Int) -> Void)? = nil
    ) async throws -> (MimeiFileType?, String?) {
        guard let hproseInstance = hproseInstance else {
            throw NSError(domain: "TweetUploadManager", code: -1, userInfo: [NSLocalizedDescriptionKey: "HproseInstance not available"])
        }
        // Media goes to this user's root host: the signed-in user, unless a caller
        // uploads on behalf of a tweet's author.
        let uploadUser = uploadUser ?? hproseInstance.appUser

        print("Starting upload to IPFS: typeIdentifier=\(typeIdentifier), fileName=\(fileName ?? "nil"), noResample=\(noResample)")
        
        // Detect media type
        let mediaType = await HproseInstance.MediaProcessor.detectMediaType(
            from: typeIdentifier,
            fileName: fileName,
            data: data
        )
        print("📎 [Upload] Detected media type: \(mediaType.rawValue) for typeIdentifier=\(typeIdentifier), fileName=\(fileName ?? "nil")")
        
        // Video needs special processing (normalization, HLS conversion)
        if mediaType == .video {
            // A video that arrived as data (a picked document): processing works on a file.
            let videoURL = try HproseInstance.MediaProcessor.writeTemporaryVideo(data, fileName: fileName)
            defer { try? FileManager.default.removeItem(at: videoURL.deletingLastPathComponent()) }
            return try await HproseInstance.MediaProcessor.processVideo(
                inputURL: videoURL,
                typeIdentifier: typeIdentifier,
                fileName: fileName,
                referenceId: referenceId,
                noResample: noResample,
                appUser: uploadUser,
                appId: hproseInstance.appId,
                progressCallback: progressCallback
            )
        }
        
        // All non-video files: just upload as-is (images, audio, documents)
        let result = try await HproseInstance.MediaProcessor.uploadRegularFile(
            data: data,
            typeIdentifier: typeIdentifier,
            fileName: fileName,
            referenceId: referenceId,
            mediaType: mediaType,
            appUser: uploadUser,
            appId: hproseInstance.appId,
            progressCallback: progressCallback
        )
        return (result, nil)
    }
    
    /// Persist each user-started operation before the queue begins its work.
    func scheduleTweetUpload(record: TweetRecord, itemData: [PendingTweetUpload.ItemData]) async throws {
        let pending = PendingTweetUpload(record: record, itemData: itemData)
        try await savePendingUpload(pending)
        UploadProgressManager.shared.enqueueUpload(pending: pending, alreadySaved: true)
    }

    func scheduleCommentUpload(comment: Tweet, to tweet: Tweet,
                               itemData: [PendingTweetUpload.ItemData], isQuoting: Bool = false) {
        enqueue(PendingTweetUpload(tweet: comment, itemData: itemData,
                                   parent: TweetRecord(tweet: tweet), isQuoting: isQuoting))
    }

    func scheduleChatMessageUpload(message: ChatMessage, itemData: [PendingTweetUpload.ItemData]) {
        let record = TweetRecord(mid: message.id, authorId: message.authorId,
                                 content: message.content, timestamp: Date(timeIntervalSince1970: message.timestamp))
        var pending = PendingTweetUpload(record: record, itemData: itemData)
        pending.recipientId = message.receiptId
        pending.chatSessionId = message.chatSessionId
        enqueue(pending)
    }

    /// Uploads new media and waits for the server to acknowledge the edit.
    /// `attachmentOrder` names every attachment in publication order: a retained
    /// attachment by its mid, a new one by its item identifier.
    func submitTweetEdit(_ record: TweetRecord, retainedAttachments: [MediaRecord],
                         itemData: [PendingTweetUpload.ItemData], attachmentOrder: [String],
                         id: UUID, embedEdit: TweetEmbedEdit? = nil) async throws {
        var pending = PendingTweetUpload(record: record, itemData: itemData, id: id)
        pending.retainedAttachments = retainedAttachments
        pending.attachmentOrder = attachmentOrder
        pending.embedEdit = embedEdit
        try await UploadProgressManager.shared.enqueueUploadAndWait(pending: pending)
    }

    func saveTweetEdit(_ record: TweetRecord, attachments: [MediaRecord]?, embedEdit: TweetEmbedEdit? = nil) async throws {
        guard let hproseInstance else { throw uploadError("System error") }
        try await hproseInstance.updateTweet(tweetId: record.mid, content: record.content ?? "",
                                            tweetAuthorId: record.authorId, attachments: attachments, embedEdit: embedEdit)
        let tweet = Tweet.getInstance(for: record.mid) ?? record.makeTweet()
        tweet.applyRenderAffectingUpdate {
            tweet.content = record.content
            if let attachments { tweet.attachments = attachments.map { $0.makeMedia() } }
            if let embedEdit {
                tweet.originalTweetId = embedEdit.tweetId.isEmpty ? nil : embedEdit.tweetId
                tweet.originalAuthorId = embedEdit.authorId.isEmpty ? nil : embedEdit.authorId
                if embedEdit.tweetId.isEmpty { tweet.parentTweetId = nil }
            }
        }
        TweetCacheManager.shared.saveTweet(tweet, userId: tweet.authorId)
    }

    func enqueue(_ pending: PendingTweetUpload) {
        UploadProgressManager.shared.enqueueUpload(pending: pending)
    }

    // The queue awaits this entire operation: attachment preparation, server
    // processing and publication all share one cancellation and background grant.
    func executeUpload(_ saved: PendingTweetUpload) async throws {
        guard let hproseInstance else { throw uploadError("System error") }
        let appUser = hproseInstance.appUser
        let isOwnTweet = saved.record.authorId == appUser.mid
        guard isOwnTweet || (saved.retainedAttachments != nil && Gadget.isResearchAdminUser(appUser)) else {
            throw uploadError("Sign in to the account that started this upload.")
        }
        // An admin editing someone's tweet uploads to that author's root host, where
        // update_tweet takes its references to the new media. Matches TweetWeb.
        let uploadUser: User
        if isOwnTweet {
            uploadUser = appUser
        } else {
            guard let author = try await hproseInstance.fetchUser(saved.record.authorId) else {
                throw uploadError("Cannot fetch tweet author")
            }
            uploadUser = author
        }
        // Compute budgets once from the staged input, before conversion changes
        // the size. A file-backed video has empty data and its own saved length.
        let budgets = saved.itemData.map { item in
            UploadTimeout.attachment(bytes: item.data.isEmpty ? item.fileSize : Int64(item.data.count))
        }
        let postDeadline = saved.type == "tweet"
            ? ContinuousClock.now.advanced(by: .seconds(budgets.reduce(UploadTimeout.json, +)))
            : nil
        var pending = saved
        try Task.checkCancellation()
        try await savePendingUpload(pending)
        var writeRouteResolved = false
        for index in pending.itemData.indices {
            let item = pending.itemData[index]
            if item.videoJobId == nil && item.cid != nil { continue }
            if item.videoJobId != nil && postDeadline == nil { continue }
            let limit = postDeadline.map { min($0, ContinuousClock.now.advanced(by: .seconds(budgets[index]))) }
            pending = try await UploadTimeout.run(until: limit) { [self, pending, writeRouteResolved] in
                var updated = pending
                if item.videoJobId == nil {
                    try await transferAttachment(at: index, in: &updated, uploadUser: uploadUser,
                                                 appId: hproseInstance.appId, reuseRoute: writeRouteResolved)
                }
                // A video is unfinished until its job returns the playback CID.
                // A resumed receipt goes straight to polling, without re-upload.
                if let limit, updated.itemData[index].videoJobId != nil {
                    try await waitForVideoJobs(&updated, uploadUser: uploadUser, indices: [index], deadline: limit)
                }
                try Task.checkCancellation()
                if let limit, ContinuousClock.now >= limit { throw URLError(.timedOut) }
                return updated
            }
            writeRouteResolved = true
            UploadProgressManager.shared.updateProgress(
                stage: .uploadingAttachments,
                message: NSLocalizedString("Uploading attachments...", comment: "Upload stage"),
                progress: 0.05 + 0.7 * Double(index + 1) / Double(pending.itemData.count))
        }

        // Comments, edits and messages retain their batched video processing.
        let jobs = pending.itemData.indices.filter { pending.itemData[$0].videoJobId != nil }
        if !jobs.isEmpty {
            try await waitForVideoJobs(&pending, uploadUser: uploadUser, indices: jobs,
                                       deadline: .now.advanced(by: .seconds(jobs.count * 600)))
        }
        try Task.checkCancellation()
        let uploaded: [MediaRecord]
        if pending.type == "tweet" && pending.publicationAttempted {
            // The node compares attachment timestamps when replaying a request ID.
            // Rebuilding MediaRecord here would give the same files new timestamps.
            uploaded = pending.record.attachments ?? []
        } else {
            uploaded = pending.itemData.compactMap { item -> MediaRecord? in
                guard let cid = item.cid else { return nil }
                return MediaRecord(mid: cid, type: MediaType.fromString(item.mediaType ?? "Image"),
                                   size: item.fileSize, fileName: item.fileName, aspectRatio: item.aspectRatio,
                                   previewMid: item.previewMid)
            }
        }
        guard uploaded.count == pending.itemData.count else { throw uploadError("Failed to upload attachment") }
        let attachments: [MediaRecord]
        if let retained = pending.retainedAttachments {
            // An edit publishes in the order its editor arranged. An edit saved by an
            // earlier version has no order and keeps that version's: retained first.
            let order = pending.attachmentOrder
                ?? retained.map(\.mid) + pending.itemData.map(\.identifier)
            var byKey = Dictionary(retained.map { ($0.mid, $0) }, uniquingKeysWith: { first, _ in first })
            for (item, record) in zip(pending.itemData, uploaded) { byKey[item.identifier] = record }
            attachments = try order.map { key in
                guard let record = byKey[key] else { throw uploadError("Failed to upload attachment") }
                return record
            }
        } else {
            attachments = uploaded
        }
        pending.record.attachments = attachments
        // A persisted marker prevents an interrupted non-idempotent publication
        // from being silently resubmitted on the next launch.
        pending.publicationAttempted = true
        try await savePendingUpload(pending)
        try Task.checkCancellation()
        UploadProgressManager.shared.updateProgress(stage: .submittingTweet,
            message: NSLocalizedString("Publishing...", comment: "Upload stage"), progress: 0.95)
        // The publish RPC can run for minutes while the node commits, with no progress
        // of its own. iOS expires a continued-processing task whose progress stalls for
        // ~30s, which cancelled the upload and reported failure even though the server
        // went on to publish. Keep progress advancing until publication returns.
        let heartbeat = startPublishHeartbeat(from: 0.95)
        defer { heartbeat.cancel() }

        if pending.retainedAttachments != nil {
            try await saveTweetEdit(pending.record, attachments: attachments, embedEdit: pending.embedEdit)
        } else if let recipient = pending.recipientId {
            let message = ChatMessage(id: pending.record.mid, authorId: pending.record.authorId,
                receiptId: recipient, chatSessionId: pending.chatSessionId ?? "",
                content: pending.record.content, timestamp: pending.record.timestamp.timeIntervalSince1970,
                attachments: attachments.map { $0.makeMedia() })
            let sent = try await hproseInstance.sendMessage(receiptId: recipient, message: message)
            guard sent.success == true else { throw uploadError(sent.errorMsg ?? "Failed to send message") }
            NotificationCenter.default.post(name: .chatMessageSent, object: nil, userInfo: ["message": sent])
        } else if let parentRecord = pending.parent {
            let comment = pending.record.makeTweet()
            // addComment writes the new comment count onto the parent it is given, so
            // pass the shared instance the screens observe. A rebuilt copy is used
            // only when none is registered, as after resuming a pending upload.
            let parent = Tweet.getInstance(for: parentRecord.mid) ?? parentRecord.makeTweet()
            // The pending operation's id names this submission: a retry after a
            // lost response resolves the same comment and the same quote tweet
            // on the node instead of creating duplicates ("-quote" keeps the
            // quote's id apart from the comment's, matching the backend's own
            // quote path).
            let requestId = pending.id.uuidString
            // Keep the independent quote request concurrent with add_comment, but
            // structured so expiration cancels both and completion awaits both.
            let quote = pending.isQuoting ? TweetRecord(
                mid: "TEMP_QUOTE_\(UUID().uuidString)", authorId: comment.authorId,
                content: comment.content, timestamp: comment.timestamp,
                originalTweetId: parent.mid, originalAuthorId: parent.authorId,
                parentTweetId: comment.parentTweetId, attachments: attachments) : nil
            async let quoteResult: Void = publishQuoteIfNeeded(quote,
                requestId: requestId + "-quote")
            var commentError: Error?
            do {
                guard try await hproseInstance.addComment(comment, to: parent, requestId: requestId) != nil else {
                    throw uploadError("Failed to post comment")
                }
            } catch { commentError = error }
            // A failed comment must not cancel the independently requested quote.
            try await quoteResult
            if let commentError { throw commentError }
        } else {
            let limit = postDeadline.map { min($0, ContinuousClock.now.advanced(by: .seconds(UploadTimeout.json))) }
            let posted = try await UploadTimeout.run(until: limit) { [pending] in
                try await hproseInstance.uploadTweet(pending.record.makeTweet(), requestId: pending.id.uuidString)
            }
            guard let posted else { throw uploadError("Failed to upload tweet") }
            NotificationCenter.default.post(name: .newTweetCreated, object: nil, userInfo: ["tweet": posted])
        }
        // A confirmed publication wins even when cancellation raced the response.
        try await removePendingUpload(pending)
    }

    // Only the first attempt can reuse a route resolved by an earlier file.
    private func transferAttachment(at index: Int, in pending: inout PendingTweetUpload,
                                    uploadUser: User, appId: String, reuseRoute: Bool) async throws {
        let item = pending.itemData[index]
        var attachment: MimeiFileType?
        var jobId: String?
        // Only media transfers are safe to retry. Publication is never
        // automatically repeated after a lost response.
        for attempt in 0...2 {
            try Task.checkCancellation()
            do {
                let count = pending.itemData.count
                let operationID = pending.id
                // Leave the last fifth of each new post's video progress for polling.
                let transferShare = UploadTimeout.deadline != nil && item.videoFile != nil ? 0.8 : 1.0
                let progress: @Sendable (String, Int) -> Void = { message, percent in
                    Task { @MainActor in
                        UploadProgressManager.shared.updateProgress(
                            stage: .uploadingAttachments, message: message,
                            progress: 0.05 + 0.7 * (Double(index) + transferShare * Double(percent) / 100) / Double(count),
                            operationID: operationID)
                    }
                }
                (attachment, jobId) = try await User.$reusesResolvedWritableUrl.withValue(reuseRoute && attempt == 0) {
                    if let videoFile = item.videoFile {
                        return try await HproseInstance.MediaProcessor.processVideo(
                            inputURL: Self.mediaDirectory(id: operationID).appendingPathComponent(videoFile),
                            typeIdentifier: item.typeIdentifier, fileName: item.fileName,
                            referenceId: nil, noResample: item.noResample,
                            appUser: uploadUser, appId: appId,
                            progressCallback: progress)
                    }
                    return try await uploadToIPFS(
                        data: item.data, typeIdentifier: item.typeIdentifier,
                        fileName: item.fileName, noResample: item.noResample,
                        uploadUser: uploadUser, progressCallback: progress)
                }
                guard attachment != nil else { throw uploadError("Failed to upload attachment") }
                break
            } catch {
                try Task.checkCancellation()
                print("[Upload] Attachment attempt \(attempt + 1) failed: \(error)")
                if attempt == 2 { throw error }
                try await Task.sleep(for: .seconds(2 * (attempt + 1)))
            }
        }
        guard let attachment else { throw uploadError("Failed to upload attachment") }
        pending.itemData[index] = PendingTweetUpload.ItemData(
            identifier: item.identifier, typeIdentifier: item.typeIdentifier, data: item.data,
            videoFile: item.videoFile,
            fileName: item.fileName, noResample: item.noResample, videoJobId: jobId,
            cid: attachment.mid, aspectRatio: attachment.aspectRatio,
            fileSize: attachment.size, mediaType: attachment.type.rawValue,
            previewMid: attachment.previewMid)
        if attachment.type == .image {
            let cacheKey = attachment.mid
            Task.detached(priority: .utility) {
                ImageCacheManager.shared.cacheImageData(item.data, forKey: cacheKey)
            }
        }
        // Keep the server receipt even if cancellation arrived during the transfer.
        try await savePendingUpload(pending)
        try Task.checkCancellation()
        if pending.recipientId == nil && (attachment.type == .video || attachment.type == .hls_video) {
            // Save the accepted video/HLS job before optional poster work, so
            // interruption here never loses the resumable video receipt.
            do {
                let posterData = if let videoFile = item.videoFile {
                    try await HproseInstance.MediaProcessor.makeVideoPoster(
                        at: Self.mediaDirectory(id: pending.id).appendingPathComponent(videoFile))
                } else {
                    try await HproseInstance.MediaProcessor.makeVideoPoster(from: item.data, fileName: item.fileName)
                }
                try Task.checkCancellation()
                let base = (item.fileName as NSString).deletingPathExtension
                let poster = try await HproseInstance.MediaProcessor.uploadRegularFile(
                    data: posterData, typeIdentifier: "public.jpeg", fileName: "\(base)_poster.jpg",
                    referenceId: nil, mediaType: .image, appUser: uploadUser,
                    appId: appId
                )
                pending.itemData[index].previewMid = poster.mid
            } catch {
                try Task.checkCancellation()
                print("[Upload] Video poster could not be uploaded; keeping the video receipt: \(error)")
            }
            if pending.itemData[index].previewMid != nil {
                try await savePendingUpload(pending)
            }
        }
    }

    /// Updates progress while the server is committing and publishing the write.
    private func startPublishHeartbeat(from start: Double) -> Task<Void, Never> {
        Task { @MainActor in
            var fraction = start
            while true {
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
                fraction += (0.99 - fraction) * 0.1
                UploadProgressManager.shared.updateProgress(stage: .submittingTweet,
                    message: NSLocalizedString("Publishing...", comment: "Upload stage"), progress: fraction)
            }
        }
    }

    private func publishQuoteIfNeeded(_ record: TweetRecord?, requestId: String? = nil) async throws {
        guard let record, let hproseInstance else { return }
        try Task.checkCancellation()
        guard try await hproseInstance.uploadTweet(record.makeTweet(), requestId: requestId) != nil else {
            throw uploadError("Failed to post tweet. Please refresh before retrying.")
        }
    }

    private func waitForVideoJobs(_ pending: inout PendingTweetUpload, uploadUser: User,
                                  indices jobIndices: [Int], deadline: ContinuousClock.Instant) async throws {
        try Task.checkCancellation()
        let rootURL = try await uploadUser.resolveWritableUrl()
        guard let host = rootURL.host, uploadUser.cloudDrivePort > 0,
              let pollURL = URL(string: "http://\(host):\(uploadUser.cloudDrivePort)") else {
            throw uploadError("Failed to check video status")
        }
        var fractions = Dictionary(uniqueKeysWithValues: jobIndices.map { ($0, 0.0) })
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            for index in jobIndices {
                guard let jobId = pending.itemData[index].videoJobId else { continue }
                let status = await checkVideoJobStatus(jobId: jobId, baseURL: pollURL)
                try Task.checkCancellation()
                // A missed response is not a failed conversion. Leave its receipt
                // intact and try the next scheduled poll without an alert.
                guard let status else { continue }
                if status.status == "failed" { throw uploadError("Video processing failed") }
                fractions[index] = max(fractions[index] ?? 0, Double(min(max(status.progress, 0), 100)) / 100)
                if status.status == "completed" {
                    guard let cid = status.cid, !cid.isEmpty else {
                        throw uploadError("Video processing completed but no ID returned")
                    }
                    let item = pending.itemData[index]
                    pending.itemData[index] = PendingTweetUpload.ItemData(
                        identifier: item.identifier, typeIdentifier: item.typeIdentifier, data: item.data,
                        videoFile: item.videoFile,
                        fileName: item.fileName, noResample: item.noResample, cid: cid,
                        aspectRatio: item.aspectRatio, fileSize: item.fileSize, mediaType: item.mediaType,
                        previewMid: item.previewMid)
                    fractions[index] = 1
                    try await savePendingUpload(pending)
                }
            }
            let fraction = fractions.values.reduce(0, +) / Double(jobIndices.count)
            let progress = UploadTimeout.deadline == nil
                ? 0.75 + 0.19 * fraction
                : 0.05 + 0.7 * (Double(jobIndices[0]) + 0.8 + 0.2 * fraction) / Double(pending.itemData.count)
            UploadProgressManager.shared.updateProgress(stage: .uploadingAttachments,
                message: NSLocalizedString("Processing on server...", comment: "Upload stage"), progress: progress)
            if jobIndices.allSatisfy({ pending.itemData[$0].videoJobId == nil }) { return }
            try await Task.sleep(for: .seconds(5))
        }
        throw uploadError("Video processing timed out")
    }

    private func uploadError(_ message: String) -> NSError {
        NSError(domain: "TweetUpload", code: -1,
                userInfo: [NSLocalizedDescriptionKey: NSLocalizedString(message, comment: "Upload error")])
    }

    // Pending data contains only Sendable records. Encoding and disk I/O stay
    // off the main actor, and each operation has its own atomic checkpoint.
    func savePendingUpload(_ pending: PendingTweetUpload) async throws {
        try await Task.detached(priority: .utility) {
            let directory = Self.pendingDirectory
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var directoryURL = directory
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try directoryURL.setResourceValues(values)
            // The first save takes ownership of the picked videos: they move out of
            // the system-purged temporary folder into this upload's own folder.
            let media = Self.mediaDirectory(id: pending.id)
            for name in pending.itemData.compactMap(\.videoFile) {
                let staged = Self.stagingDirectory.appendingPathComponent(name)
                guard FileManager.default.fileExists(atPath: staged.path) else { continue }
                try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
                try FileManager.default.moveItem(at: staged, to: media.appendingPathComponent(name))
            }
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .millisecondsSince1970
            try encoder.encode(pending).write(to: Self.pendingURL(pending),
                                             options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }.value
    }

    func removePendingUpload(_ pending: PendingTweetUpload) async throws {
        try await removePendingUpload(at: Self.pendingURL(pending), id: pending.id)
    }

    func removePendingUpload(id: UUID) async throws {
        try await removePendingUpload(at: Self.pendingURL(id: id), id: id)
    }

    private func removePendingUpload(at url: URL, id: UUID) async throws {
        try await Task.detached(priority: .utility) {
            for file in [url, Self.mediaDirectory(id: id)] where FileManager.default.fileExists(atPath: file.path) {
                try FileManager.default.removeItem(at: file)
            }
        }.value
    }

    func pendingUploads() async throws -> [PendingTweetUpload] {
        try await Task.detached(priority: .utility) {
            let directory = Self.pendingDirectory
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .millisecondsSince1970
            var uploads: [PendingTweetUpload] = []
            if FileManager.default.fileExists(atPath: directory.path) {
                uploads = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                    .filter { $0.pathExtension == "json" }
                    .map { try decoder.decode(PendingTweetUpload.self, from: Data(contentsOf: $0)) }
            }
            // Keep the previous version's valid pending file available for an
            // explicit Retry/Discard. Merely opening the app never rewrites it.
            if FileManager.default.fileExists(atPath: Self.legacyPendingURL.path) {
                let data = try Data(contentsOf: Self.legacyPendingURL)
                let keys = try JSONSerialization.jsonObject(with: data) as? [String: Any]
                if keys?["record"] != nil {
                    uploads.append(try decoder.decode(PendingTweetUpload.self, from: data))
                } else {
                    let legacy = try decoder.decode(LegacyPendingUpload.self, from: data)
                    var pending = PendingTweetUpload(record: legacy.tweet, itemData: legacy.itemData,
                                                     retryCount: legacy.retryCount, videoJobId: legacy.videoJobId)
                    pending.usesLegacyFile = true
                    // Old checkpoints did not record whether publication began.
                    pending.publicationAttempted = true
                    uploads.append(pending)
                }
            }
            return uploads.sorted { $0.timestamp < $1.timestamp }
        }.value
    }

    private struct LegacyPendingUpload: Decodable {
        let tweet: TweetRecord
        let itemData: [PendingTweetUpload.ItemData]
        let retryCount: Int
        let videoJobId: String?
    }

    nonisolated private static var legacyPendingURL: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("pendingTweetUpload.json")
    }

    nonisolated private static func pendingURL(_ pending: PendingTweetUpload) -> URL {
        pending.usesLegacyFile == true ? legacyPendingURL : pendingURL(id: pending.id)
    }

    nonisolated private static func pendingURL(id: UUID) -> URL {
        pendingDirectory.appendingPathComponent(id.uuidString + ".json")
    }

    nonisolated private static var pendingDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("PendingUploads", isDirectory: true)
    }

    /// Where a picked video waits until its upload is saved. Temporary, so a pick
    /// that is never posted is purged by the system.
    nonisolated static var stagingDirectory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("UploadStaging", isDirectory: true)
    }

    /// Where an item's video file is now: its upload's folder once the upload is
    /// saved, the staging folder before that.
    nonisolated static func videoFileURL(_ name: String, uploadID: UUID) -> URL {
        let saved = mediaDirectory(id: uploadID).appendingPathComponent(name)
        return FileManager.default.fileExists(atPath: saved.path) ? saved : stagingDirectory.appendingPathComponent(name)
    }

    /// The videos a saved upload owns; removed with the upload.
    nonisolated private static func mediaDirectory(id: UUID) -> URL {
        pendingDirectory.appendingPathComponent("Media", isDirectory: true)
            .appendingPathComponent(id.uuidString, isDirectory: true)
    }
}

// MARK: - Video Job Status Management
extension TweetUploadManager {
    
    private func checkVideoJobStatus(jobId: String, baseURL: URL?) async -> VideoConversionStatus? {
        guard let baseURL = baseURL else { return nil }
        
        let statusURL = baseURL.appendingPathComponent("process-zip/status/\(jobId)")
        print("DEBUG: Checking video job status at: \(statusURL)")
        
        let config = URLSessionConfiguration.default
        let timeout = min(30, UploadTimeout.deadline.map { UploadTimeout.remaining(until: $0) } ?? 30)
        guard timeout > 0 else { return nil }
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout
        let session = URLSession(configuration: config)
        
        do {
            let (responseData, response) = try await session.data(from: statusURL)
            
            if let httpResponse = response as? HTTPURLResponse {
                if httpResponse.statusCode == 200 {
                    return try parseVideoStatusResponse(responseData: responseData)
                } else if httpResponse.statusCode == 404 {
                    print("DEBUG: Video job not found: \(jobId)")
                    return nil
                } else {
                    print("DEBUG: Video job status check failed with HTTP \(httpResponse.statusCode)")
                    return nil
                }
            }
        } catch {
            print("DEBUG: Video job status check error: \(error)")
        }
        
        return nil
    }
    
    private func parseVideoStatusResponse(responseData: Data) throws -> VideoConversionStatus {
        guard let responseString = String(data: responseData, encoding: .utf8) else {
            throw NSError(domain: "TweetUploadManager", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid response encoding"])
        }
        
        guard let jsonData = responseString.data(using: .utf8) else {
            throw NSError(domain: "TweetUploadManager", code: -1, userInfo: [NSLocalizedDescriptionKey: "Failed to convert response to data"])
        }
        
        let json = try JSONSerialization.jsonObject(with: jsonData, options: []) as? [String: Any]
        
        let status = json?["status"] as? String ?? "unknown"
        let progress = json?["progress"] as? Int ?? 0
        let message = json?["message"] as? String
        let cid = json?["cid"] as? String
        
        return VideoConversionStatus(
            status: status,
            progress: progress,
            message: message,
            cid: cid
        )
    }
    
}

// Values only: safe to encode and save away from the main actor.
extension TweetUploadManager {
    struct PendingTweetUpload: Codable, Sendable {
        let id: UUID
        var record: TweetRecord
        var itemData: [ItemData]
        let timestamp: Date
        let retryCount: Int
        let videoJobId: String?
        var parent: TweetRecord?
        var isQuoting: Bool
        var recipientId: String?
        var chatSessionId: String?
        var publicationAttempted: Bool
        var usesLegacyFile: Bool?
        /// Non-nil marks an edit of the existing tweet `record.mid`: the attachments it
        /// keeps alongside the new media in `itemData`.
        var retainedAttachments: [MediaRecord]?
        /// An edit's publication order: retained attachments by mid, new media by
        /// `ItemData.identifier`.
        var attachmentOrder: [String]?
        /// Optional so drafts saved before embed editing still decode unchanged.
        var embedEdit: TweetEmbedEdit?

        @MainActor var tweet: Tweet { record.makeTweet() }
        var type: String {
            if retainedAttachments != nil { return "edit" }
            return recipientId != nil ? "chat" : (parent != nil ? "comment" : "tweet")
        }
        var hasVideos: Bool { itemData.contains { Self.isVideo($0.typeIdentifier) } }
        private static func isVideo(_ type: String) -> Bool {
            let value = type.lowercased()
            return ["video", "movie", "quicktime", "mpeg", "mp4", "m4v", "mov", "avi", "mkv", "webm"].contains { value.contains($0) }
        }

        @MainActor
        init(tweet: Tweet, itemData: [ItemData], retryCount: Int = 0, videoJobId: String? = nil,
             parent: TweetRecord? = nil, isQuoting: Bool = false) {
            self.init(record: TweetRecord(tweet: tweet), itemData: itemData, retryCount: retryCount,
                      videoJobId: videoJobId, parent: parent, isQuoting: isQuoting)
        }

        init(record: TweetRecord, itemData: [ItemData], retryCount: Int = 0, videoJobId: String? = nil,
             parent: TweetRecord? = nil, isQuoting: Bool = false, id: UUID = UUID()) {
            self.id = id
            self.record = record
            self.itemData = itemData
            timestamp = Date()
            self.retryCount = retryCount
            self.videoJobId = videoJobId
            self.parent = parent
            self.isQuoting = isQuoting
            publicationAttempted = false
        }

        struct ItemData: Codable, Sendable {
            let identifier: String
            let typeIdentifier: String
            /// The item's bytes. Empty when `videoFile` holds them.
            let data: Data
            /// A video stays a file from the picker to the upload instead of living in
            /// `data`, which kept the whole video in memory and in every saved checkpoint.
            /// The name of a file in `stagingDirectory` until the upload is first saved,
            /// then in `mediaDirectory(id:)` of its upload (see `savePendingUpload`).
            let videoFile: String?
            let fileName: String
            let noResample: Bool
            let videoJobId: String? // Per-item job ID for video processing
            let cid: String? // Actual CID after upload (for both videos and images)
            let aspectRatio: Float? // Aspect ratio
            let fileSize: Int64? // File size
            let mediaType: String? // MediaType (Image, Video, hls_video, etc.)
            var previewMid: String? // Uploaded image preview or video poster, if any
            
            init(identifier: String, typeIdentifier: String, data: Data, videoFile: String? = nil, fileName: String, noResample: Bool = false, videoJobId: String? = nil, cid: String? = nil, aspectRatio: Float? = nil, fileSize: Int64? = nil, mediaType: String? = nil, previewMid: String? = nil) {
                self.identifier = identifier
                self.typeIdentifier = typeIdentifier
                self.data = data
                self.videoFile = videoFile
                self.fileName = fileName
                self.noResample = noResample
                self.videoJobId = videoJobId
                self.cid = cid
                self.aspectRatio = aspectRatio
                self.fileSize = fileSize
                self.mediaType = mediaType
                self.previewMid = previewMid
            }
        }
        
    }
}

// MARK: - Array Extension
extension Array {
    func chunked(into size: Int) -> [[Element]] {
        return stride(from: 0, to: count, by: size).map {
            Array(self[$0 ..< Swift.min($0 + size, count)])
        }
    }
}

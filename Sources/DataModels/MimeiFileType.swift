import Foundation
import Combine

class MimeiFileType: Identifiable, Codable, Hashable, ObservableObject, @unchecked Sendable { // Conform to Hashable and ObservableObject
    var id: String { mid }  // Computed property that returns mid
    var mid: MimeiId
    var type: MediaType    // Image
    let size: Int64?
    var fileName: String?
    let timestamp: Date
    let aspectRatio: Float?
    /// A smaller image copy or a video's JPEG poster (at most ~200 KB), uploaded alongside
    /// the media. Image feeds may load it; video playback always uses `mid`. Nil for
    /// small images and older media without an uploaded preview/poster.
    let previewMid: MimeiId?
    
    /// Returns the effective aspect ratio - defaults to 1.0 for images if aspectRatio is null
    var effectiveAspectRatio: Float {
        if type == .image {
            return aspectRatio ?? 1.0
        }
        return aspectRatio ?? 1.0  // Default to 1.0 for all media types as fallback
    }
    
    // Cached URL for callers that need a pre-resolved attachment URL.
    @Published private var _cachedUrl: String?
    
    // Read-only accessor. _cachedUrl is @Published (Combine requires main-actor writes);
    // the only mutator is setAuthor() (@MainActor), and init/decode write it before the
    // instance is shared. Keeping this read-only prevents an off-main caller from racing
    // the @Published storage.
    var url: String? { _cachedUrl }
    
    /// Update the URL based on the author's baseUrl
    private func updateUrl(with baseUrl: URL?) {
        guard let baseUrl = baseUrl else {
            _cachedUrl = nil
            return
        }
        
        // Only videos (HLS) need the full URL with baseUrl
        // Images use the getUrl() method when rendering
        if type == .hls_video {
            let path = mid.count > Constants.MIMEI_ID_LENGTH ? "ipfs/\(mid)" : "mm/\(mid)"
            _cachedUrl = baseUrl.appendingPathComponent(path).absoluteString
        } else {
            _cachedUrl = nil
        }
    }
    
    /// Snapshot the author's current base URL for callers that read `url` directly.
    @MainActor
    func setAuthor(_ author: User) {
        updateUrl(with: author.baseUrl)
    }
    
    enum CodingKeys: String, CodingKey {
        case mid
        case type
        case size
        case fileName
        case timestamp
        case aspectRatio
        case url
        case previewMid
    }
    
    init(mid: MimeiId, mediaType: MediaType, size: Int64? = nil, fileName: String? = nil, timestamp: Date = Date(timeIntervalSince1970: Date().timeIntervalSince1970), aspectRatio: Float? = nil, url: String? = nil, previewMid: MimeiId? = nil) {
        self.mid = mid
        self.type = mediaType
        self.size = size
        self.fileName = fileName
        self.timestamp = timestamp
        self.aspectRatio = aspectRatio
        self.previewMid = previewMid
        self._cachedUrl = url
    }
    
    // Convenience initializer that accepts String for backward compatibility during transition
    init(mid: String, type: String, size: Int64? = nil, fileName: String? = nil, timestamp: Date = Date(timeIntervalSince1970: Date().timeIntervalSince1970), aspectRatio: Float? = nil, url: String? = nil) {
        self.mid = mid
        self.type = MediaType.fromString(type)
        self.size = size
        self.fileName = fileName
        self.timestamp = timestamp
        self.aspectRatio = aspectRatio
        self.previewMid = nil
        self._cachedUrl = url
    }
    
    required init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        mid = try container.decode(String.self, forKey: .mid)
        
        // Handle both String and MediaType decoding for backward compatibility
        if let mediaType = try? container.decode(MediaType.self, forKey: .type) {
            type = mediaType
        } else if let typeString = try? container.decode(String.self, forKey: .type) {
            type = MediaType.fromString(typeString)
        } else {
            type = .unknown
        }
        
        size = try container.decodeIfPresent(Int64.self, forKey: .size)
        fileName = try container.decodeIfPresent(String.self, forKey: .fileName)
        aspectRatio = try container.decodeIfPresent(Float.self, forKey: .aspectRatio)
        previewMid = try container.decodeIfPresent(String.self, forKey: .previewMid)
        _cachedUrl = try container.decodeIfPresent(String.self, forKey: .url)

        // Robust timestamp decoding
        if let doubleValue = try? container.decode(Double.self, forKey: .timestamp) {
            timestamp = Date(timeIntervalSince1970: doubleValue / 1000)
        } else if let stringValue = try? container.decode(String.self, forKey: .timestamp),
                  let doubleValue = Double(stringValue) {
            timestamp = Date(timeIntervalSince1970: doubleValue / 1000)
        } else {
            timestamp = Date(timeIntervalSince1970: Date().timeIntervalSince1970)
        }
        
        // Note: author is not decoded; callers may snapshot its base URL via setAuthor().
    }
    
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(mid, forKey: .mid)
        try container.encode(type, forKey: .type)
        try container.encodeIfPresent(size, forKey: .size)
        try container.encodeIfPresent(fileName, forKey: .fileName)
        try container.encodeIfPresent(aspectRatio, forKey: .aspectRatio)
        try container.encodeIfPresent(previewMid, forKey: .previewMid)
        try container.encodeIfPresent(_cachedUrl, forKey: .url)
        
        // Encode timestamp as Unix timestamp in milliseconds
        let timestampMillis = Int64(timestamp.timeIntervalSince1970 * 1000)
        try container.encode(timestampMillis, forKey: .timestamp)
    }
    
    func getUrl(_ baseUrl: URL) -> URL? {
        Self.url(for: mid, baseUrl: baseUrl)
    }

    /// What a feed-size image load fetches: the preview when this image has one, else
    /// `originalURL` itself. `originalURL` is this attachment's `getUrl(baseUrl)`; the
    /// preview lives on the same node, so only the final path component changes.
    func previewOrOriginalURL(_ originalURL: URL) -> URL {
        guard let previewMid, originalURL.lastPathComponent == mid else { return originalURL }
        let baseUrl = originalURL.deletingLastPathComponent().deletingLastPathComponent()
        return Self.url(for: previewMid, baseUrl: baseUrl) ?? originalURL
    }

    /// A video's uploaded JPEG poster on `baseUrl`'s node, which feeds show as the video's
    /// cover. Nil for non-videos and for videos uploaded without one. Never a playback URL.
    func videoPoster(baseUrl: URL) -> VideoPoster? {
        guard type == .video || type == .hls_video,
              let previewMid,
              let url = Self.url(for: previewMid, baseUrl: baseUrl) else { return nil }
        return VideoPoster(mid: previewMid, url: url)
    }

    private static func url(for mid: MimeiId, baseUrl: URL) -> URL? {
        let path = mid.count > Constants.MIMEI_ID_LENGTH ? "ipfs/\(mid)" : "mm/\(mid)"
        return baseUrl.appendingPathComponent(path)
    }
    
    // Implement the hash(into:) method for Hashable conformance
    func hash(into hasher: inout Hasher) {
        hasher.combine(mid) // Use the unique identifier (mid) for hashing
    }
    
    // Implement the == operator for Hashable conformance
    static func == (lhs: MimeiFileType, rhs: MimeiFileType) -> Bool {
        return lhs.mid == rhs.mid // Compare based on the unique identifier (mid)
    }
}

/// A video attachment's poster image (`previewMid`), as a value that can cross actors.
struct VideoPoster: Sendable, Hashable {
    let mid: MimeiId
    let url: URL
}

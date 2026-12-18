import Foundation
@preconcurrency import hprose

enum UserCacheStatus: String {
    case unknown
    case fresh
    case stale
    case refreshing
    case refreshFailed
}

@MainActor
class User: ObservableObject, @MainActor Codable, @MainActor Identifiable, @MainActor Hashable {
    // MARK: - Singleton Dictionary
    private static var userInstances: [MimeiId: User] = [:]
    static let userInstancesQueue = DispatchQueue(label: "user.instances.queue")
    
    // MARK: - Properties
    @Published var mid: MimeiId
    /// Where this user's reads go. The value lives in `UserRoutes`, not on this object:
    /// a route belongs to the app's view of the network, not to a user, and every copy,
    /// cache load and merge of a user used to be able to rewrite it. Assigning here
    /// records an access-node route; a root host adopted after a successful write
    /// outranks it until that route fails.
    var baseUrl: URL? {
        get { UserRoutes.shared.readRoute(for: mid) }
        set { routeDidChange(UserRoutes.shared.setAccessRoute(newValue, for: mid)) }
    }

    /// The resolved root host, refreshed before every mutation (a post's attachments
    /// share one refresh, see `reusesResolvedWritableUrl`). Setting it does not
    /// change where reads go — `HproseInstance.adoptWriteRouteForReads` does that once a
    /// write has actually succeeded.
    var writableUrl: URL? {
        get { UserRoutes.shared.writableRoute(for: mid) }
        set { routeDidChange(UserRoutes.shared.setWritableRoute(newValue, for: mid)) }
    }

    /// `baseUrl` is no longer `@Published`, so anything observing this user through
    /// SwiftUI has to be told by hand when the route it reads through moves.
    private func routeDidChange(_ changed: Bool) {
        guard changed else { return }
        objectWillChange.send()
        if mid == HproseInstance.shared.appUser.mid {
            schedulePersistIfAppUser()
        }
    }
    @Published var name: String?
    @Published var username: String?
    @Published var password: String?
    @Published var avatar: MimeiId? {
        didSet {
            if avatar != oldValue && mid == HproseInstance.shared.appUser.mid {
                schedulePersistIfAppUser()
            }
        }
    }
    @Published var email: String?
    @Published var profile: String?
    @Published var timestamp: Date
    @Published var lastLogin: Date?
    @Published var cloudDrivePort: Int = 0
    @Published var domainToShare: String?
    
    @Published var tweetCount: Int? {
        didSet {
            if let count = tweetCount, count < 0 { tweetCount = 0; return }
            if tweetCount != oldValue && mid == HproseInstance.shared.appUser.mid {
                schedulePersistIfAppUser()
            }
        }
    }
    @Published var followingCount: Int? {
        didSet {
            if let count = followingCount, count < 0 { followingCount = 0; return }
            if followingCount != oldValue && mid == HproseInstance.shared.appUser.mid {
                schedulePersistIfAppUser()
            }
        }
    }
    @Published var followersCount: Int? {
        didSet {
            if let count = followersCount, count < 0 { followersCount = 0; return }
            if followersCount != oldValue && mid == HproseInstance.shared.appUser.mid {
                schedulePersistIfAppUser()
            }
        }
    }
    @Published var bookmarksCount: Int? {
        didSet {
            if let count = bookmarksCount, count < 0 { bookmarksCount = 0; return }
            if bookmarksCount != oldValue && mid == HproseInstance.shared.appUser.mid {
                schedulePersistIfAppUser()
            }
        }
    }
    @Published var favoritesCount: Int? {
        didSet {
            if let count = favoritesCount, count < 0 { favoritesCount = 0; return }
            if favoritesCount != oldValue && mid == HproseInstance.shared.appUser.mid {
                schedulePersistIfAppUser()
            }
        }
    }
    @Published var commentsCount: Int? {
        didSet {
            // Ensure count never goes below zero
            if let count = commentsCount, count < 0 {
                commentsCount = 0
                return
            }
        }
    }
    
    // Absent in legacy responses/caches; used only for compatible server routing.
    var storageFormat: String?
    @Published var hostIds: [MimeiId]? // hostIds[0]=writable host, hostIds[1]=best access node
    /// For read RPCs, hostIds[1] is the access node. Single-host users store the
    /// same node in hostIds[0] and hostIds[1].
    var accessHostId: MimeiId? { hostIds.flatMap { $0.count > 1 ? $0[1] : $0.first } }
    @Published var hasAcceptedTerms: Bool = false // Terms of Service acceptance
    @Published var publicKey: String?
    @Published var agentPublicKey: String? // Public key for AI agent authentication
    
    public var hproseClient: HproseClient? {
        get {
            guard let baseUrl = baseUrl else {
                return nil
            }

            // 15s timeout for regular operations (detect slow/dead servers quickly).
            // Clients are shared per (URL, timeout) — never mutate the returned client.
            return HproseInstance.shared.clientPool.getClientByUrl(for: baseUrl.absoluteString, timeout: 15)
        }
    }

    /// Hprose client targeting the user's writable node. Use for any RPC that
    /// mutates server-side data (uploads, toggles, edits, deletes) so the
    /// request lands directly on the writable host instead of being delegated.
    /// Returns nil when the writable URL hasn't been resolved yet — callers
    /// should treat that as an error.
    ///
    /// Default timeout: 10s (fast-fail on bad servers; file uploads use URLSession
    /// with its own 10-minute timeout). Clients are shared per (URL, timeout) —
    /// callers needing a longer timeout must use `writableClient(timeout:)` instead
    /// of mutating the returned client.
    public var writableClient: HproseClient? {
        return writableClient(timeout: 10)
    }

    /// Writable-node client with a specific timeout class (e.g. extended timeouts
    /// for slow toggle/delete/edit mutations).
    public func writableClient(timeout: TimeInterval) -> HproseClient? {
        guard let writableUrl = writableUrl else {
            return nil
        }
        return HproseInstance.shared.clientPool.getClientByUrl(for: writableUrl.absoluteString, timeout: timeout)
    }
    
    @MainActor
    func resetClients() {
        // With clientPool, we don't need to manually close clients
        // The pool manages lifecycle. We can clear the pool for specific URLs if needed
        if let baseUrl = baseUrl {
            let urlString = "\(baseUrl)/webapi/"
            HproseInstance.shared.clientPool.clear(for: urlString)
        }
        
        if let writableUrl = writableUrl {
            let urlString = "\(writableUrl)/webapi/"
            HproseInstance.shared.clientPool.clear(for: urlString)
        }
    }
    
    @Published var fansList: [MimeiId]? // List of MimeiId
    // A list read may finish after a local follow change or a newer refresh.
    // The revision lets the writer discard that obsolete response before merging it.
    private(set) var followingListRevision: UInt64 = 0
    @Published var followingList: [MimeiId]? {
        didSet {
            // Even an unchanged refresh supersedes any older in-flight response.
            followingListRevision &+= 1
            if followingList != oldValue {
                schedulePersistIfAppUser()
            }
        }
    }
    @Published var bookmarkedTweets: [MimeiId]? {
        didSet {
            if bookmarkedTweets != oldValue && mid == HproseInstance.shared.appUser.mid {
                schedulePersistIfAppUser()
            }
        }
    }
    @Published var favoriteTweets: [MimeiId]? {
        didSet {
            if favoriteTweets != oldValue && mid == HproseInstance.shared.appUser.mid {
                schedulePersistIfAppUser()
            }
        }
    }
    @Published var repliedTweets: [MimeiId]? // List of MimeiId
    @Published var commentsList: [MimeiId]? // List of MimeiId
    @Published var topTweets: [MimeiId]? // List of MimeiId
    @Published var userBlackList: [MimeiId]? // List of MimeiId
    @Published var cacheStatus: UserCacheStatus = .unknown

    var hasValidUsername: Bool {
        guard let username else { return false }
        return !username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    
    var id: String { mid }  // Computed property that returns mid

    /// Coalesces persistence of property changes into a single deferred `saveUser`.
    ///
    /// `mergeUserData` sets many @Published fields in one synchronous batch. Calling
    /// `saveUser` inline from every didSet ran JSONEncoder + NSManagedObjectContext.perform
    /// re-entrantly in each setter on the @MainActor, starving UI input and the video
    /// coordinator during feed/appUser refresh. This defers the save to the next run-loop
    /// tick and collapses a whole batch of property changes into a single cache write.
    /// Only the app user is persisted (matches the previous guard).
    private var persistScheduled = false
    private func schedulePersistIfAppUser() {
        guard mid == HproseInstance.shared.appUser.mid else { return }
        guard !persistScheduled else { return }
        persistScheduled = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.persistScheduled = false
            TweetCacheManager.shared.saveUser(self)
        }
    }

    // MARK: - Initialization
    init(
        mid: MimeiId = Constants.GUEST_ID,
        baseUrl: URL? = nil,
        name: String? = nil,
        username: String? = nil,
        password: String? = nil,
        avatar: MimeiId? = nil,
        email: String? = nil,
        profile: String? = nil,
        cloudDrivePort: Int = 0,
        domainToShare: String? = nil,
        hostIds: [MimeiId]? = nil,
        publicKey: String? = nil,
        hasAcceptedTerms: Bool = false
    ) {
        self.mid = mid
        self.name = name
        self.username = username
        self.password = password
        self.avatar = User.sanitizedAvatarId(avatar)
        self.email = email
        self.profile = profile
        self.timestamp = Date.now
        self.lastLogin = Date.now
        self.cloudDrivePort = cloudDrivePort
        self.domainToShare = domainToShare
        self.tweetCount = nil
        self.followingCount = nil
        self.followersCount = nil
        self.bookmarksCount = nil
        self.favoritesCount = nil
        self.commentsCount = nil
        self.hostIds = hostIds
        self.publicKey = publicKey
        self.hasAcceptedTerms = hasAcceptedTerms
        self.cacheStatus = .unknown
        // Recorded through UserRoutes, so it can only happen once the object exists.
        if let baseUrl { self.baseUrl = baseUrl }
    }
    
    // MARK: - Factory Methods
    static func getInstance(mid: MimeiId) -> User {
        return userInstancesQueue.sync {
            if let existingUser = User.userInstances[mid] {
                return existingUser
            }
            let newUser = User(mid: mid)
            User.userInstances[mid] = newUser
            return newUser
        }
    }
    
    /// Get all user instances (for search functionality)
    static func getAllInstances() -> [String: User] {
        return userInstancesQueue.sync {
            return userInstances
        }
    }
    
    /// Update user instance with backend data. Keep current baseUrl
    static func from(dict: [String: Any]) throws -> User {
        do {
            // Convert NSArray objects to proper JSON arrays and handle type conversions
            var sanitizedDict = dict
            var explicitNullFields: Set<String> = []
            for (key, value) in dict {
                if key == CodingKeys.avatar.rawValue {
                    if let avatar = value as? String,
                       let sanitizedAvatar = sanitizedAvatarId(avatar) {
                        sanitizedDict[key] = sanitizedAvatar
                    } else {
                        sanitizedDict.removeValue(forKey: key)
                    }
                } else if let nsArray = value as? NSArray {
                    // Convert NSArray to Swift Array
                    let swiftArray = nsArray.compactMap { $0 as? String }
                    sanitizedDict[key] = swiftArray
                } else if key == "cloudDrivePort" {
                    // Handle cloudDrivePort: convert to Int from String, NSNumber, or Int
                    if let number = value as? NSNumber {
                        sanitizedDict[key] = number.intValue
                    } else if let string = value as? String, let intValue = Int(string) {
                        sanitizedDict[key] = intValue
                    } else if value is Int {
                        // Already Int, keep as is
                        sanitizedDict[key] = value
                    } else {
                        // Invalid type, use 0 as default
                        sanitizedDict[key] = 0
                    }
                } else if !JSONSerialization.isValidJSONObject([key: value]) {
                } else if value is NSNull {
                    explicitNullFields.insert(key)
                }
            }
            
            let jsonData = try JSONSerialization.data(withJSONObject: sanitizedDict, options: [])
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .millisecondsSince1970
            let decodedUser = try decoder.decode(User.self, from: jsonData)
            guard decodedUser.hasValidUsername else {
                throw NSError(domain: "User", code: -2, userInfo: [NSLocalizedDescriptionKey: "Invalid user data: username is empty"])
            }
            
            updateUserInstance(with: decodedUser, nilFieldsToClear: explicitNullFields)
            return userInstancesQueue.sync {
                User.userInstances[decodedUser.mid]!
            }
        } catch {
            if let decodingError = error as? DecodingError {
                switch decodingError {
                case .keyNotFound(let key, let context):
                    print("ERROR: [User.from] Missing key '\(key)' at path: \(context.codingPath)")
                case .typeMismatch(let type, let context):
                    print("ERROR: [User.from] Type mismatch for type '\(type)' at path: \(context.codingPath)")
                case .valueNotFound(let type, let context):
                    print("ERROR: [User.from] Value not found for type '\(type)' at path: \(context.codingPath)")
                case .dataCorrupted(let context):
                    print("ERROR: [User.from] Data corrupted at path: \(context.codingPath)")
                @unknown default:
                    print("ERROR: [User.from] Unknown decoding error")
                }
            }
            throw NSError(domain: "User", code: -1, userInfo: [NSLocalizedDescriptionKey: "Cannot decode dict to user: \(error.localizedDescription)"])
        }
    }

    nonisolated static func sanitizedAvatarId(_ value: String?) -> MimeiId? {
        guard let value else { return nil }

        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let lowercased = trimmed.lowercased()
        let nullSentinels: Set<String> = ["null", "nil", "none", "undefined", "<null>", "(null)"]
        guard !nullSentinels.contains(lowercased) else { return nil }
        guard trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else { return nil }
        guard trimmed.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        guard !trimmed.contains("://"),
              !trimmed.contains("/"),
              !trimmed.contains("\\") else {
            return nil
        }

        return trimmed
    }
    
    
    static func updateUserInstance(
        with user: User,
        _ shouldUpdateBaseUrl: Bool = false,
        nilFieldsToClear: Set<String> = []
    ) {
        let instance = getInstance(mid: user.mid)
        
        // Update synchronously if already on MainActor, otherwise dispatch to MainActor
        if Thread.isMainThread {
            mergeUserData(
                into: instance,
                from: user,
                shouldUpdateBaseUrl: shouldUpdateBaseUrl,
                nilFieldsToClear: nilFieldsToClear
            )
        } else {
            DispatchQueue.main.async {
                mergeUserData(
                    into: instance,
                    from: user,
                    shouldUpdateBaseUrl: shouldUpdateBaseUrl,
                    nilFieldsToClear: nilFieldsToClear
                )
            }
        }
    }

    private static func mergeUserData(
        into instance: User,
        from user: User,
        shouldUpdateBaseUrl: Bool,
        nilFieldsToClear: Set<String>
    ) {
        instance.name = user.name ?? instance.name
        if user.hasValidUsername {
            instance.username = user.username
        }
        instance.password = user.password ?? instance.password
        if let avatar = sanitizedAvatarId(user.avatar) {
            instance.avatar = avatar
        }
        instance.email = user.email ?? instance.email
        instance.profile = user.profile ?? instance.profile
        instance.timestamp = user.timestamp
        instance.lastLogin = user.lastLogin ?? instance.lastLogin
        instance.cloudDrivePort = user.cloudDrivePort
        instance.domainToShare = user.domainToShare ?? instance.domainToShare
        instance.hostIds = user.hostIds ?? instance.hostIds
        instance.storageFormat = user.storageFormat ?? instance.storageFormat
        instance.publicKey = user.publicKey ?? instance.publicKey
        instance.agentPublicKey = user.agentPublicKey ?? instance.agentPublicKey

        // Base URLs are only committed from validated routes or cache load. Both are
        // access-node routes; a root host adopted after a write outranks them in
        // UserRoutes, so this cannot undo one.
        if shouldUpdateBaseUrl, let newBaseUrl = user.baseUrl {
            instance.baseUrl = newBaseUrl
        }
        if let v = user.tweetCount {
            if instance.tweetCount != v {
                print("DEBUG: [User.updateUserInstance] Updating tweetCount from \(instance.tweetCount ?? 0) to \(v) for user \(instance.mid)")
            }
            instance.tweetCount = v
        }
        if let v = user.followingCount { instance.followingCount = v }
        if let v = user.followersCount { instance.followersCount = v }
        if let v = user.bookmarksCount { instance.bookmarksCount = v }
        if let v = user.favoritesCount { instance.favoritesCount = v }
        if let v = user.commentsCount { instance.commentsCount = v }

        // Update collection properties only when the source provided them.
        // Empty arrays are still authoritative; nil means "not included".
        if let v = user.fansList { instance.fansList = v }
        if let v = user.followingList { instance.followingList = v }
        if let v = user.bookmarkedTweets { instance.bookmarkedTweets = v }
        if let v = user.favoriteTweets { instance.favoriteTweets = v }
        if let v = user.repliedTweets { instance.repliedTweets = v }
        if let v = user.commentsList { instance.commentsList = v }
        if let v = user.topTweets { instance.topTweets = v }
        if let v = user.userBlackList { instance.userBlackList = v }

        for field in nilFieldsToClear {
            switch field {
            case CodingKeys.name.rawValue:
                instance.name = nil
            case CodingKeys.password.rawValue:
                instance.password = nil
            case CodingKeys.avatar.rawValue:
                break
            case CodingKeys.email.rawValue:
                instance.email = nil
            case CodingKeys.profile.rawValue:
                instance.profile = nil
            case CodingKeys.domainToShare.rawValue:
                instance.domainToShare = nil
            case CodingKeys.publicKey.rawValue:
                instance.publicKey = nil
            case CodingKeys.agentPublicKey.rawValue:
                instance.agentPublicKey = nil
            default:
                break
            }
        }
    }
    
    // CodingKeys to handle @Published properties
    enum CodingKeys: String, CodingKey {
        case storageFormat
        case mid, baseUrl, writableUrl, name, username, password, avatar, email, profile, timestamp, lastLogin, cloudDrivePort, domainToShare
        case tweetCount, followingCount, followersCount, bookmarksCount, favoritesCount, commentsCount
        case hostIds, publicKey, agentPublicKey, fansList, followingList, bookmarkedTweets, favoriteTweets, repliedTweets, commentsList, topTweets, userBlackList
    }
    
    // Required initializer for Codable
    required init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        
        mid = try container.decode(String.self, forKey: .mid)
        storageFormat = try container.decodeIfPresent(String.self, forKey: .storageFormat)
        // Routes are not decoded from a user payload. The backend sends a baseUrl of its
        // own and the app has always ignored it; where a cached route should be restored
        // it comes through UserRecord, which records it explicitly.
        _ = try container.decodeIfPresent(URL.self, forKey: .baseUrl)
        _ = try container.decodeIfPresent(URL.self, forKey: .writableUrl)
        name = try container.decodeIfPresent(String.self, forKey: .name)
        username = try container.decodeIfPresent(String.self, forKey: .username)
        password = try container.decodeIfPresent(String.self, forKey: .password)
        avatar = User.sanitizedAvatarId(try container.decodeIfPresent(String.self, forKey: .avatar))
        email = try container.decodeIfPresent(String.self, forKey: .email)
        profile = try container.decodeIfPresent(String.self, forKey: .profile)
        timestamp = try container.decodeIfPresent(Date.self, forKey: .timestamp) ?? Date.now
        lastLogin = try container.decodeIfPresent(Date.self, forKey: .lastLogin)
        cloudDrivePort = try container.decodeIfPresent(Int.self, forKey: .cloudDrivePort) ?? 0
        domainToShare = try container.decodeIfPresent(String.self, forKey: .domainToShare)
        
        tweetCount = try container.decodeIfPresent(Int.self, forKey: .tweetCount)
        followingCount = try container.decodeIfPresent(Int.self, forKey: .followingCount)
        followersCount = try container.decodeIfPresent(Int.self, forKey: .followersCount)
        bookmarksCount = try container.decodeIfPresent(Int.self, forKey: .bookmarksCount)
        favoritesCount = try container.decodeIfPresent(Int.self, forKey: .favoritesCount)
        commentsCount = try container.decodeIfPresent(Int.self, forKey: .commentsCount)
        
        hostIds = try container.decodeIfPresent([String].self, forKey: .hostIds)
        publicKey = try container.decodeIfPresent(String.self, forKey: .publicKey)
        agentPublicKey = try container.decodeIfPresent(String.self, forKey: .agentPublicKey)
        
        fansList = try container.decodeIfPresent([String].self, forKey: .fansList)
        followingList = try container.decodeIfPresent([String].self, forKey: .followingList)
        bookmarkedTweets = try container.decodeIfPresent([String].self, forKey: .bookmarkedTweets)
        favoriteTweets = try container.decodeIfPresent([String].self, forKey: .favoriteTweets)
        repliedTweets = try container.decodeIfPresent([String].self, forKey: .repliedTweets)
        commentsList = try container.decodeIfPresent([String].self, forKey: .commentsList)
        topTweets = try container.decodeIfPresent([String].self, forKey: .topTweets)
        userBlackList = try container.decodeIfPresent([String].self, forKey: .userBlackList)
        cacheStatus = .unknown
    }
    
    // Encode method for Codable
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        
        try container.encode(mid, forKey: .mid)
        try container.encodeIfPresent(storageFormat, forKey: .storageFormat)
        // NOW caching baseUrl for faster app restarts
        // Safe because retry mechanism automatically re-resolves if IP changed
        // The access route: reading from a root host is session state (see UserRoutes).
        try container.encodeIfPresent(UserRoutes.shared.accessRoute(for: mid), forKey: .baseUrl)
        // Don't cache writableUrl - resolved fresh from hostIds each time
        // try container.encodeIfPresent(writableUrl, forKey: .writableUrl)
        try container.encodeIfPresent(name, forKey: .name)
        try container.encodeIfPresent(username, forKey: .username)
        try container.encodeIfPresent(password, forKey: .password)
        try container.encodeIfPresent(User.sanitizedAvatarId(avatar), forKey: .avatar)
        try container.encodeIfPresent(email, forKey: .email)
        try container.encodeIfPresent(profile, forKey: .profile)
        try container.encode(timestamp, forKey: .timestamp)
        try container.encodeIfPresent(lastLogin, forKey: .lastLogin)
        try container.encode(cloudDrivePort, forKey: .cloudDrivePort)
        try container.encodeIfPresent(domainToShare, forKey: .domainToShare)
        
        try container.encodeIfPresent(tweetCount, forKey: .tweetCount)
        try container.encodeIfPresent(followingCount, forKey: .followingCount)
        try container.encodeIfPresent(followersCount, forKey: .followersCount)
        try container.encodeIfPresent(bookmarksCount, forKey: .bookmarksCount)
        try container.encodeIfPresent(favoritesCount, forKey: .favoritesCount)
        try container.encodeIfPresent(commentsCount, forKey: .commentsCount)
        
        try container.encodeIfPresent(hostIds, forKey: .hostIds)
        try container.encodeIfPresent(publicKey, forKey: .publicKey)
        try container.encodeIfPresent(agentPublicKey, forKey: .agentPublicKey)
        
        try container.encodeIfPresent(fansList, forKey: .fansList)
        try container.encodeIfPresent(followingList, forKey: .followingList)
        try container.encodeIfPresent(bookmarkedTweets, forKey: .bookmarkedTweets)
        try container.encodeIfPresent(favoriteTweets, forKey: .favoriteTweets)
        try container.encodeIfPresent(repliedTweets, forKey: .repliedTweets)
        try container.encodeIfPresent(commentsList, forKey: .commentsList)
        try container.encodeIfPresent(topTweets, forKey: .topTweets)
        try container.encodeIfPresent(userBlackList, forKey: .userBlackList)
    }
    
    var isGuest: Bool {
        return mid == Constants.GUEST_ID
    }
    
    /**
     * Check if the app user is in this user's blacklist
     * @param appUserId The app user's ID to check
     * @return true if app user is blacklisted, false otherwise
     */
    func isUserBlacklisted(_ appUserId: MimeiId) -> Bool {
        return userBlackList?.contains(appUserId) ?? false
    }
    
    var avatarUrl: String? {
        if let avatar = avatar {
            // Use user's baseUrl if available, otherwise fallback to HproseInstance.baseUrl
            // This ensures avatars load even when cached user doesn't have baseUrl yet (e.g., at app startup)
            let effectiveBaseUrl = baseUrl ?? HproseInstance.baseUrl
            return avatar.count > Constants.MIMEI_ID_LENGTH ? "\(effectiveBaseUrl)/ipfs/\(avatar)" :  "\(effectiveBaseUrl)/mm/\(avatar)"
        }
        return nil
    }
    
    /// Checks if the user's cached data has expired (30 minutes)
    /// Returns true if the user is not cached or if the cache has expired
    func hasExpired() async -> Bool {
        // Check if user exists in cache and if cache has expired
        return await TweetCacheManager.shared.hasExpired(mid: mid)
    }

    // MARK: - Hashable
    static func == (lhs: User, rhs: User) -> Bool {
        return lhs.mid == rhs.mid
    }
    
    func hash(into hasher: inout Hasher) {
        hasher.combine(mid)
    }
    
    // MARK: - Writable URL Resolution

    /// Tracks an in-flight `resolveWritableUrl()` call so concurrent first-time
    /// callers all await the same Task instead of each performing a redundant
    /// network resolution.
    private var resolveWritableUrlTask: Task<URL, Error>?

    /// Set by `TweetUploadManager.executeUpload` around a post's later attachments so
    /// they reuse the route its first attachment resolved. A task-local keeps this to
    /// that upload: other writes made meanwhile still resolve fresh. Upload retries set
    /// `writableUrl` to nil first, so a retry always resolves again.
    @TaskLocal static var reusesResolvedWritableUrl = false

    /// Returns the writable URL for the user, resolving hostIds[0] fresh unless the
    /// current task is inside `reusesResolvedWritableUrl`.
    /// Throws if no host ID is configured or the writable host can't be reached;
    /// otherwise always returns a valid URL.
    @MainActor
    func resolveWritableUrl() async throws -> URL {
        if User.reusesResolvedWritableUrl, let writableUrl {
            return writableUrl
        }

        // A timed upload must be able to cancel its own lookup without
        // inheriting another caller's wait or shortening that caller's timeout.
        if UploadTimeout.deadline != nil {
            return try await performWritableUrlResolution()
        }

        // Coalesce concurrent callers onto a single in-flight Task.
        if let inFlight = resolveWritableUrlTask {
            print("DEBUG: [resolveWritableUrl] Awaiting in-flight resolve Task")
            return try await inFlight.value
        }

        let task = Task<URL, Error> { @MainActor in
            defer { self.resolveWritableUrlTask = nil }
            return try await self.performWritableUrlResolution()
        }
        resolveWritableUrlTask = task
        return try await task.value
    }

    @MainActor
    private func performWritableUrlResolution() async throws -> URL {
        // Keep the active root read route while resolving a fresh write endpoint.
        // Callers must stop on a resolution error, never reuse the previous write URL.
        guard let hostId = self.hostIds?.first, !hostId.isEmpty else {
            print("ERROR: [resolveWritableUrl] hostIds[0] is nil or empty")
            throw NSError(domain: "HproseService", code: -1, userInfo: [
                NSLocalizedDescriptionKey: NSLocalizedString("Upload server not configured. Please set Host ID in profile settings.", comment: "Upload error")
            ])
        }

        print("DEBUG: [resolveWritableUrl] Resolving fresh IP for writable host \(hostId)")

        // NodePool caches read-access nodes (hostIds[1]) only, so the write route is
        // resolved with `usePool: false`: no pooled entry is reused and none is
        // recorded. Writes are rare next to reads, so a fresh resolution per write
        // is cheap and keeps the pool free of write-host entries.
        // IPv6 write routes are fine; only share URLs need a v4 literal.
        if let hostIP = await HproseInstance.shared.getHostIP(hostId, v4Only: false, usePool: false) {
            let url = try HproseInstance.resolvedNodeURL(for: hostIP)
            print("DEBUG: [resolveWritableUrl] ✅ Health-checked IP: \(hostIP)")
            self.writableUrl = url
            return url
        }

        print("ERROR: [resolveWritableUrl] getHostIP returned nil for hostId: \(hostId)")
        DiagnosticLog.error("write", "resolveWritableUrl: getHostIP returned nil for hostId \(hostId)")
        throw NSError(domain: "HproseService", code: -1, userInfo: [
            NSLocalizedDescriptionKey: NSLocalizedString("Upload server not responding. Please try again later.", comment: "Upload error"),
            NSLocalizedFailureReasonErrorKey: "Writable host \(hostId) failed health check"
        ])
    }
}

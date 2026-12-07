import Foundation

@MainActor
final class UserStore {
    static let shared = UserStore()

    private init() {}

    func user(mid: MimeiId) -> User {
        User.getInstance(mid: mid)
    }

    /// Disk records can hydrate followings on cold start, but cannot replace live
    /// relationships when a cached tweet or search result loads later.
    @discardableResult
    func hydrateFromCache(
        _ record: UserRecord,
        shouldUpdateBaseUrl: Bool = false
    ) -> User {
        let instance = user(mid: record.mid)
        var cachedRecord = record
        if instance.followingList != nil {
            cachedRecord.followingList = nil
        }
        if instance.followingCount != nil {
            cachedRecord.followingCount = nil
        }
        return merge(cachedRecord, shouldUpdateBaseUrl: shouldUpdateBaseUrl)
    }

    @discardableResult
    func merge(
        _ decoded: DecodedUserRecord,
        shouldUpdateBaseUrl: Bool = false
    ) -> User {
        merge(
            decoded.record,
            shouldUpdateBaseUrl: shouldUpdateBaseUrl,
            nilFieldsToClear: decoded.explicitNullFields
        )
    }

    @discardableResult
    func merge(
        _ record: UserRecord,
        shouldUpdateBaseUrl: Bool = false,
        nilFieldsToClear: Set<String> = []
    ) -> User {
        let instance = User.getInstance(mid: record.mid)
        merge(record, into: instance, shouldUpdateBaseUrl: shouldUpdateBaseUrl, nilFieldsToClear: nilFieldsToClear)
        return instance
    }

    private func merge(
        _ record: UserRecord,
        into instance: User,
        shouldUpdateBaseUrl: Bool,
        nilFieldsToClear: Set<String>
    ) {
        instance.name = record.name ?? instance.name
        if record.hasValidUsername {
            instance.username = record.username
        }
        instance.password = record.password ?? instance.password
        if let avatar = User.sanitizedAvatarId(record.avatar) {
            instance.avatar = avatar
        }
        instance.email = record.email ?? instance.email
        instance.profile = record.profile ?? instance.profile
        instance.timestamp = record.timestamp
        instance.lastLogin = record.lastLogin ?? instance.lastLogin
        instance.cloudDrivePort = record.cloudDrivePort
        instance.domainToShare = record.domainToShare ?? instance.domainToShare
        instance.hostIds = record.hostIds ?? instance.hostIds
        instance.storageFormat = record.storageFormat ?? instance.storageFormat
        instance.hasAcceptedTerms = record.hasAcceptedTerms
        instance.publicKey = record.publicKey ?? instance.publicKey
        instance.agentPublicKey = record.agentPublicKey ?? instance.agentPublicKey

        // A record carries an access-node route. UserRoutes ranks a root host adopted
        // after a write above it, so this cannot undo one.
        if shouldUpdateBaseUrl, let baseUrl = record.baseUrl {
            instance.baseUrl = baseUrl
        }
        instance.tweetCount = record.tweetCount ?? instance.tweetCount
        instance.followingCount = record.followingCount ?? instance.followingCount
        instance.followersCount = record.followersCount ?? instance.followersCount
        instance.bookmarksCount = record.bookmarksCount ?? instance.bookmarksCount
        instance.favoritesCount = record.favoritesCount ?? instance.favoritesCount
        instance.commentsCount = record.commentsCount ?? instance.commentsCount

        instance.fansList = record.fansList ?? instance.fansList
        if let followingList = record.followingList {
            instance.followingList = followingList
        }
        instance.bookmarkedTweets = record.bookmarkedTweets ?? instance.bookmarkedTweets
        instance.favoriteTweets = record.favoriteTweets ?? instance.favoriteTweets
        instance.repliedTweets = record.repliedTweets ?? instance.repliedTweets
        instance.commentsList = record.commentsList ?? instance.commentsList
        instance.topTweets = record.topTweets ?? instance.topTweets
        instance.userBlackList = record.userBlackList ?? instance.userBlackList

        clearExplicitNullFields(nilFieldsToClear, from: instance)
    }

    private func clearExplicitNullFields(_ fields: Set<String>, from instance: User) {
        for field in fields {
            switch field {
            case User.CodingKeys.name.rawValue:
                instance.name = nil
            case User.CodingKeys.password.rawValue:
                instance.password = nil
            case User.CodingKeys.avatar.rawValue:
                instance.avatar = nil
            case User.CodingKeys.email.rawValue:
                instance.email = nil
            case User.CodingKeys.profile.rawValue:
                instance.profile = nil
            case User.CodingKeys.domainToShare.rawValue:
                instance.domainToShare = nil
            case User.CodingKeys.hostIds.rawValue:
                instance.hostIds = nil
            case User.CodingKeys.publicKey.rawValue:
                instance.publicKey = nil
            case User.CodingKeys.agentPublicKey.rawValue:
                instance.agentPublicKey = nil
            default:
                break
            }
        }
    }
}

@MainActor
final class TweetStore {
    static let shared = TweetStore()

    private init() {}

    func tweet(mid: MimeiId) -> Tweet? {
        Tweet.getInstance(for: mid)
    }

    @discardableResult
    func merge(
        _ record: TweetRecord,
        author: User? = nil,
        prewarmHeight: Bool = true
    ) -> Tweet {
        let instance = Tweet.getInstance(for: record.mid)
            ?? Tweet.getInstance(mid: record.mid, authorId: record.authorId)
        // Author and serving route are local context, not removable tweet content.
        if let author, instance.author !== author { instance.author = author }
        update(instance, with: record)
        if prewarmHeight {
            TweetHeightPrewarmer.shared.prewarm(instance)
        }
        return instance
    }

    @discardableResult
    func update(_ tweet: Tweet, with record: TweetRecord) -> Tweet {
        tweet.storageFormat = record.storageFormat ?? tweet.storageFormat
        if let readNodeURL = record.readNodeURL { tweet.readNodeURL = readNodeURL }
        tweet.applyRenderAffectingUpdate {
            // These are full snapshots. Missing/null content fields remove old values;
            // only getInstance's partial placeholder updates preserve missing fields.
            tweet.content = record.content
            tweet.title = record.title
            tweet.originalTweetId = record.originalTweetId
            tweet.originalAuthorId = record.originalAuthorId
            tweet.quotedCommentAuthorId = record.quotedCommentAuthorId
            tweet.parentTweetId = record.parentTweetId
            // Viewer flags may be absent when a read has no viewer context.
            if let favorites = record.favorites, favorites != tweet.favorites { tweet.favorites = favorites }
            if record.favoriteCount != tweet.favoriteCount { tweet.favoriteCount = record.favoriteCount }
            if record.bookmarkCount != tweet.bookmarkCount { tweet.bookmarkCount = record.bookmarkCount }
            if record.retweetCount != tweet.retweetCount { tweet.retweetCount = record.retweetCount }
            if record.commentCount != tweet.commentCount { tweet.commentCount = record.commentCount }
            // Compare the whole media value so removals and metadata edits both apply.
            if record.attachments != tweet.attachments?.map(MediaRecord.init(media:)) {
                tweet.attachments = record.attachments?.map { $0.makeMedia(author: tweet.author) }
            }
            tweet.isPrivate = record.isPrivate
            tweet.downloadable = record.downloadable
            tweet.timestamp = record.timestamp
        }
        return tweet
    }
}

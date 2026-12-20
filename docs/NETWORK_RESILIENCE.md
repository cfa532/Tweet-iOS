# Network Resilience & Caching Strategy

**Last Updated:** December 29, 2025  
**Status:** Active

## Overview

The Tweet-iOS app is designed to work seamlessly in challenging network environments through a comprehensive caching strategy and server-friendly network handling. This document outlines the implementation details and best practices.

## 🏗️ Architecture

### Multi-Layer Caching System

1. **Core Data Cache** (`TweetCacheManager`)
   - Persistent storage for tweets and users
   - 7-day cache expiration
   - Automatic cleanup and size management
   - LRU eviction strategy

2. **Memory Cache** (`SharedAssetCache`)
   - Video assets and players
   - 5-minute expiration
   - Background cleanup timer
   - Priority-based preloading

3. **Image Cache** (`ImageCacheManager`)
   - Compressed image storage
   - 500MB disk cache limit
   - Memory warning handling

4. **Video Cache** (`SharedAssetCache`)
   - Video player instances
   - Background restoration
   - Memory-efficient management

5. **BlackList** (`BlackList`)
   - Failed resource tracking
   - Automatic blacklisting after 14+ failures over 1+ week
   - Prevents repeated attempts to load broken content
   - Persistence: UserDefaults (primary) + iCloud (backup)
   - Survives cache clearing and app reinstallation

## 🚫 BlackList System

### Purpose

The BlackList system tracks media resources (images, videos) that repeatedly fail to load and automatically blacklists them after persistent failures. This prevents the app from wasting time and bandwidth on broken content.

### Tracking Mechanism

**Candidate List:**
- First failure: Resource added to candidates
- Subsequent failures: Failure count incremented
- Success: Resource removed from candidates

**Blacklist:**
- Resources promoted to blacklist after **14+ failures** over **1+ week**
- Once blacklisted, resource is never attempted again
- Permanent until app reinstallation (if iCloud unavailable)

### Implementation

```swift
// Recording failures
BlackList.shared.recordFailure("QmXXXXX...")

// Recording success (removes from candidates)
BlackList.shared.recordSuccess("QmXXXXX...")

// Checking before loading
if BlackList.shared.isBlacklisted(mediaID) {
    // Skip loading, show placeholder
    return
}
```

### Persistence Strategy

**Primary Storage:** UserDefaults
- Fast, local, immediate reads/writes
- Source of truth for runtime behavior
- Survives cache clearing but NOT reinstallation

**Backup Storage:** iCloud Key-Value Store
- Best-effort sync across devices
- Survives app reinstallation
- Graceful degradation if iCloud unavailable
- No user configuration required

**Load Order:**
1. Read from UserDefaults (authoritative)
2. If missing, fallback to iCloud
3. If both empty, start fresh

**Save Order:**
1. Write to UserDefaults first (immediate)
2. Mirror to iCloud (background sync)

### Benefits

- ✅ **Bandwidth Savings**: Stops retrying broken resources
- ✅ **Performance**: No wasted time on dead content
- ✅ **User Experience**: Faster loading, fewer errors
- ✅ **Server-Friendly**: Reduces load on IPFS gateways
- ✅ **Persistent**: Survives cache clears and reinstallation
- ✅ **Zero Config**: Works automatically, no user action required

### Monitoring

```swift
let (candidates, blacklisted) = BlackList.shared.getStats()
print("BlackList: \(candidates) candidates, \(blacklisted) blacklisted")
```

## 🔄 Cache-First Loading Strategy

### TweetListView Implementation

```swift
// Step 1: Load from cache first for instant UX
let tweetsFromCache = try await tweetFetcher(page, pageSize, true)
await MainActor.run {
    tweets.mergeTweets(tweetsFromCache.compactMap { $0 })
    isLoading = false
    initialLoadComplete = true
}

// Step 2: Load from server to update with fresh data (non-blocking, no retry)
Task {
    await loadFromServer(page: page, pageSize: pageSize)
}
```

### Benefits
- ✅ **Instant Display**: Cache data loads immediately
- ✅ **Fresh Data**: Server updates happen in background
- ✅ **No Blocking**: UI remains responsive
- ✅ **Offline Support**: Works without network connection
- ✅ **Server-Friendly**: No retry mechanisms to overload servers

## 🌐 Network Resilience Features

### NetworkMonitor

```swift
class NetworkMonitor: ObservableObject {
    @Published var isConnected = false
    @Published var connectionType: ConnectionType = .unknown
    
    var hasReliableConnection: Bool
    var hasAnyConnection: Bool
}
```

### Connection Types
- **WiFi/Ethernet**: Reliable connection for data operations
- **Cellular**: Available but may be slower
- **Unknown**: Conservative handling

### Server-Friendly Loading

```swift
private func loadFromServer(page: UInt, pageSize: UInt) async {
    let networkMonitor = NetworkMonitor.shared
    
    // Skip server loading if no network connection
    guard networkMonitor.hasAnyConnection else {
        print("No network connection available, skipping server load")
        return
    }
    
    // Single attempt - no retries to prevent server overload
    do {
        let tweetsFromServer = try await tweetFetcher(page, pageSize, false)
        // Process server data...
    } catch {
        print("Server load failed: \(error)")
        // Continue with cached data only
    }
}
```

## 🔄 Smart IP Resolution with Retry Strategy

### Overview

The distributed Tweet network uses multiple server nodes. Users are dynamically assigned to nodes, and node IPs can change over time. The app uses a smart retry strategy to handle IP changes while minimizing unnecessary provider lookups.

### The Problem with Old Code

**Scenario: Server IP Changes**

When a server node's IP changed (e.g., `183.156.84.30:8002` → `183.156.84.30:8003`), the old code would:
1. Try cached IP (fails)
2. Retry with same cached IP (fails)
3. Retry again with same cached IP (fails)
4. Give up - stuck for 30 minutes until cache expires

**Root Cause:**
```swift
// Old code: Early return with stale IP
if cachedUser.username != nil && !hasExpired && 
   cachedUser.baseUrl != nil && !baseUrl.isEmpty {
    return cachedUser  // ❌ Stale IP never refreshed!
}
```

### New Strategy: Smart First-Attempt + Force-Retry

**Critical Design Decision:**

Read-only IP addresses (`baseUrl`) **ARE NOW persisted to disk** (see `User.swift` line 520) thanks to the smart retry mechanism:
```swift
// NOW caching baseUrl for faster app restarts
// Safe because retry mechanism automatically re-resolves if IP changed
try container.encodeIfPresent(baseUrl, forKey: .baseUrl)
// Don't cache writableUrl - resolved fresh from hostIds each time
```

**Why IP Caching is Now Safe:**
- ✅ **Retry safety net**: If cached IP fails, retry auto-resolves fresh IP
- ✅ **Server migrations handled**: Old IP fails → Retry gets new IP → Success
- ⚡ **Faster restarts**: Uses cached IP if still valid (most common case)
- 🎯 **Automatic correction**: Stale IPs fixed within 1-2 seconds

**Impact:**
- ⚡ **App Restart**: Uses cached IP first (fast path)
- 🔄 **If IP Changed**: First attempt fails → Retry resolves fresh IP
- 💾 **Within Session**: IPs cached in memory AND disk
- 🔒 **Thread-Safe**: Singleton pattern prevents duplicate resolutions

**Flow on App Restart (IP Cached):**
```
1. Load User from Core Data
   └─ baseUrl = "http://183.156.84.30:8002" (from last session) ✅
   └─ username, avatar, etc. = from cache ✅

2. First fetchUser call
   └─ Uses cached baseUrl from disk
   └─ Attempt 1: Try cached IP (usually still valid)
   
3. Possible outcomes:
   └─ IP still valid → Success immediately (fast path!) ✅
   └─ IP changed → Retry 2 calls getProviderIP() → Gets new IP → Success ✅

4. Subsequent calls in same session
   └─ baseUrl != nil (updated if needed)
   └─ Uses current valid IP (fast!)
```

**Implementation in `updateUserFromServer()`:**

```swift
func updateUserFromServer(_ userId: String, baseUrl: String = ...) async throws -> User? {
    for attempt in 1...3 {
        // First attempt: Use provided baseUrl (fast, usually works)
        // Note: On app restart, baseUrl is empty → forces resolution
        if attempt == 1 && !baseUrl.isEmpty {
            user.baseUrl = URL(string: baseUrl)
        } 
        // Retry attempts: Force fresh IP resolution
        else {
            guard let providerIP = try await self.getProviderIP(userId) else {
                throw NSError(...)
            }
            user.baseUrl = URL(string: "http://\(providerIP)")!
        }
        
        try await updateUserFromServerInternal(user)
        return user  // Success!
    }
}
```

### When to Use Empty String

**Force IP Resolution from First Attempt** (pass `baseUrl: ""`):
- ✅ **App initialization** - IPs not persisted, must resolve fresh
- ✅ **Explicit user refresh** - Pull-to-refresh wants latest data
- ✅ **After extended background** - Connections may have changed
- ✅ **Manual profile refresh** - User explicitly requesting fresh data

**Use Default BaseUrl** (appUser.baseUrl or cached):
- ✅ **Normal user fetches** - Author loading, quick lookups
- ✅ **Background updates** - Use memory-cached IP first
- ✅ **Within-session calls** - IP likely still valid
- 📝 **Note**: On app restart, default is empty (IPs not persisted) → auto-resolves

**Automatic Empty BaseUrl Scenarios:**
- App restart (baseUrl = nil in cache → converted to "" by default parameter)
- Cache cleared (baseUrl = nil)
- First-time user lookup (no cached data)

### Flow Examples

**Scenario 1: Within Active Session (IP Cached in Memory)**

**Attempt 1:**
```
fetchUser(userId) → uses cached IP "http://183.156.84.30:8002"
└─ If cached IP still valid → Success (fast!) ✅
└─ If cached IP stale → Fails, proceed to retry
```

**Attempt 2:**
```
Retry → getProviderIP(userId) → "183.156.84.30:8003" (new IP!)
└─ Try with fresh IP → Success (recovered!) ✅
```

**Attempt 3:**
```
Retry → getProviderIP(userId) → "183.156.84.30:8003"
└─ Last chance with fresh IP
```

**Scenario 2: After App Restart with IP Change (IP Cached)**

**Server migrated from `:8002` to `:8003` while app was closed**

**On Restart:**
```
1. Load User from Core Data
   └─ mid, username, avatar, etc. = from disk ✅
   └─ baseUrl = "http://183.156.84.30:8002" (cached from last session)
   
2. First fetchUser call
   └─ baseUrl param = appUser.baseUrl?.absoluteString
   └─ param = "http://183.156.84.30:8002" (cached IP)
```

**Attempt 1:**
```
fetchUser(userId, baseUrl: "http://183.156.84.30:8002") → Try cached IP
└─ Connection to :8002 fails (server moved to :8003)
└─ Error: "Connection reset by peer"
```

**Attempt 2:**
```
Retry → Forced fresh IP resolution
└─ Calls getProviderIP(userId)
└─ Gets new IP: "183.156.84.30:8003"
└─ Try with fresh IP → Success! ✅
└─ Updates cached baseUrl in memory and disk
```

**Key Point:** With IP caching + smart retry, we get **fast restarts when IP unchanged** AND **automatic correction when IP changed**!

### Persistence Strategy

**What IS Persisted (Core Data):**
```swift
// User.swift - encode() method
✅ mid, username, password
✅ name, avatar, email, profile
✅ tweetCount, followersCount, followingCount
✅ bookmarksCount, favoritesCount
✅ hostIds, fansList, followingList, etc.
✅ baseUrl (NEW) - Read node IP for faster restarts
```

**What is NOT Persisted:**
```swift
// User.swift - encode() method (commented out)
❌ writableUrl    // Upload node IP - resolved fresh from hostIds each time
```

**Rationale:**

**baseUrl (Read Node) - NOW CACHED:**
- ✅ Safe with retry mechanism (auto-corrects if stale)
- ⚡ Faster app restarts (usually IP unchanged)
- 🔄 Self-healing (retry resolves new IP if changed)
- 📊 95%+ hit rate (IPs stable most of the time)

**writableUrl (Upload Node) - NOT CACHED:**
- ⚠️ More volatile (upload nodes can change more frequently)
- 🔒 Security: Resolve fresh from hostIds each upload
- 📝 Less frequently used (only during uploads)
- 🎯 Always current upload node

### Benefits

- ⚡ **Faster app restarts** - Uses disk-cached IPs (skip provider lookup)
- 🔄 **Automatic recovery** - IP changes handled on retry attempts
- 💰 **Reduced provider load** - Most restarts reuse valid cached IPs
- 🎯 **Smart fallback** - Re-resolves only when connection fails
- 🛡️ **Handles migrations** - Server moves auto-detected and recovered (1-2s delay)
- 🔒 **Self-healing** - Stale IPs corrected automatically via retry
- ⚠️ **No permanent stale** - Bad IPs fixed and updated in cache
- 📊 **Optimistic caching** - Assume IP valid (95%+ hit rate), correct if wrong

### Key Functions

**fetchUser():**
```swift
/// - Parameters:
///   - userId: The user ID to fetch
///   - baseUrl: Initial baseUrl (use "" to skip cache and force IP resolution)
/// - Note: First attempt uses provided baseUrl; retries automatically force fresh IP resolution
```

**updateUserFromServer():**
```swift
/// - Parameters:
///   - userId: The user ID to fetch
///   - baseUrl: BaseUrl to use for FIRST attempt. Retries always force fresh IP resolution.
/// - Note: Pass empty string "" to force fresh IP resolution from first attempt
```

### Debug Logging

```
DEBUG: [updateUserFromServer] Attempt 1/3 - Using provided baseUrl: http://183.156.84.30:8002
DEBUG: [updateUserFromServer] Attempt 1/3 failed: Connection reset by peer
DEBUG: [updateUserFromServer] Attempt 2/3 - Re-resolving provider IP, old baseUrl: http://183.156.84.30:8002
DEBUG: [updateUserFromServer] ✅ Setting baseUrl to provider IP: 183.156.84.30:8003
DEBUG: [updateUserFromServer] Attempt 2/3 succeeded!
```

---

## 🚀 IP Cache System (NEW - December 2025)

### Overview

To further improve network resilience and performance, we implemented an **IP cache system** that stores validated IPs for 30 minutes. This eliminates redundant health checks and significantly improves response times.

### Architecture

```swift
private struct IPCacheEntry {
    let ip: String
    let timestamp: Date
    
    var isExpired: Bool {
        // 30 minute expiry
        return Date().timeIntervalSince(timestamp) > 1800
    }
}
```

### Cache Integration with Health Checks

**Previous System (Before December 2025):**
- Every IP check called `/health` endpoint
- Network request required for each validation
- ~2-5 seconds per health check
- Repeated checks for same IP

**New System (December 2025):**
- HTTP HEAD requests instead of `/health` endpoint
- IP cache with 30-minute validity
- Instant response for cached IPs (< 1ms)
- Thread-safe concurrent access
- Automatic expiry and cleanup

### Performance Impact

| Operation | Without Cache | With Cache | Improvement |
|-----------|---------------|------------|-------------|
| First IP check | ~2-5s | ~2-5s | Same (needs validation) |
| Repeated IP checks | ~2-5s each | < 1ms | **>2000x faster** |
| App restart (same IP) | ~2-5s | < 1ms | **Instant** |
| Batch operations | Multiple network calls | Single cache lookup | **Massive** |

### Cache Behavior

**When Checking IP Health:**

1. **Cache Hit (IP valid within 30 min)**
   ```
   getCachedIP("192.168.1.100") → ✅ true
   └─ Instant return (< 1ms)
   └─ No network request
   ```

2. **Cache Miss or Expired**
   ```
   getCachedIP("192.168.1.100") → ❌ false
   └─ Perform HTTP HEAD request
   └─ If successful: Cache IP for 30 minutes
   └─ If failed: Don't cache (let it retry next time)
   ```

3. **Automatic Cleanup**
   ```
   cleanupExpiredCache()
   └─ Runs periodically
   └─ Removes entries older than 30 minutes
   └─ Prevents memory bloat
   ```

### HTTP HEAD Health Checks

**Replaced endpoint-based health checks with HTTP HEAD requests:**

**Benefits:**
- ✅ **More Efficient**: No response body (lower bandwidth)
- ✅ **Faster**: 5-second timeout vs previous approach
- ✅ **Standard Protocol**: Uses HTTP HEAD method
- ✅ **Universal**: Works with any HTTP server
- ✅ **Cache-Friendly**: Integrates with IP cache

**Implementation:**
```swift
private func isServerHealthy(_ hproseClient: HproseClient) async -> Bool {
    // 1. Extract base URL from client URI
    // Client URI: "http://IP:PORT/webapi/" -> Test: "http://IP:PORT/" (server, not endpoint)
    guard let fullURL = URL(string: hproseClient.uri),
          let scheme = fullURL.scheme,
          let host = fullURL.host else {
        return false
    }
    
    // Construct base URL (without /webapi/) - test server availability
    var baseURLString = "\(scheme)://\(host)"
    if let port = fullURL.port {
        baseURLString += ":\(port)"
    }
    baseURLString += "/"
    
    let cacheKey = host + (fullURL.port.map { ":\($0)" } ?? "")
    
    // 2. Check cache first - instant response
    if getCachedIP(cacheKey) {
        return true  // < 1ms
    }
    
    // 3. Perform HTTP HEAD request to BASE URL (test server, not service)
    var request = URLRequest(url: URL(string: baseURLString)!, timeoutInterval: 5.0)
    request.httpMethod = "HEAD"
    
    let (_, response) = try await URLSession.shared.data(for: request)
    
    // 4. Cache validated IPs
    if let httpResponse = response as? HTTPURLResponse,
       (200...299).contains(httpResponse.statusCode) {
        cacheIP(cacheKey)  // Cache for 30 minutes
        return true
    }
    
    return false
}
```

### Parallel IP Testing

IPs are tested in **batches of 2** for optimal performance:

```swift
// Test IPs in pairs (batches of 2)
let batchSize = 2
for batchStart in stride(from: 0, to: ipAddresses.count, by: batchSize) {
    let batch = Array(ipAddresses[batchStart..<batchEnd])
    
    // Test this batch in parallel
    await withTaskGroup(of: (String, Bool)?.self) { group in
        for ip in batch {
            group.addTask {
                // Check cache first
                let isHealthy = await self.isServerHealthyWithTimeout(client, timeout: 10.0)
                return (ip, isHealthy)
            }
        }
        
        // Return IMMEDIATELY when first healthy IP found
        for await result in group {
            if let (ip, isHealthy) = result, isHealthy {
                group.cancelAll()  // Cancel remaining checks
                return ip
            }
        }
    }
}
```

**Why Batches of 2?**
- ⚡ Balances parallelism with resource usage
- 🔋 Prevents overwhelming network
- ⏱️ First success cancels remaining batch
- 📊 Optimal for typical 2-4 IPs returned

### Manual Cache Control

For advanced scenarios, cache can be manually controlled:

```swift
// Invalidate specific IP (when connection fails after cache hit)
HproseInstance.shared.invalidateIPCache(for: "192.168.1.100")

// Clear entire cache (during logout or network change)
HproseInstance.shared.clearIPCache()

// Check cache statistics
let stats = HproseInstance.shared.getCacheStats()
print("Cached IPs: \(stats.count)")
```

### Integration with Retry Strategy

The IP cache works seamlessly with the existing retry strategy:

**Attempt 1 (Fast Path):**
```
1. Use cached baseUrl from disk
2. Check IP cache → ✅ Hit (< 1ms)
3. Skip health check, use IP immediately
4. Success! ✅ (total: ~100ms)
```

**Attempt 2 (IP Changed):**
```
1. Cached IP fails (server moved)
2. Call getProviderIP() → resolves new IP
3. New IP checked → cached for 30 min
4. Success with new IP ✅ (total: ~2-3s)
```

### Thread Safety

All cache operations are thread-safe using `NSLock`:

```swift
private var ipCache: [String: IPCacheEntry] = [:]
private let ipCacheLock = NSLock()

private func cacheIP(_ ip: String) {
    ipCacheLock.lock()
    defer { ipCacheLock.unlock() }
    
    ipCache[ip] = IPCacheEntry(ip: ip, timestamp: Date())
}
```

### Benefits Summary

- ⚡ **>2000x Faster**: Repeated IP checks (< 1ms vs ~2-5s)
- 🔋 **Battery Savings**: Fewer network requests
- 📊 **Reduced Server Load**: Fewer health check requests
- 🚀 **Instant App Restarts**: Cached IPs work immediately
- 🔒 **Thread-Safe**: Concurrent access protected
- ♻️ **Automatic Cleanup**: Expired entries removed
- 🎯 **Self-Healing**: Failed IPs not cached, can retry
- 📱 **Better UX**: Faster responses, less waiting

### Debug Logging

```
DEBUG: [IPCache] Cache HIT for IP: 192.168.1.100 (age: 127s)
DEBUG: [isServerHealthy] ✅ HEAD request succeeded: http://192.168.1.100/webapi/ (status: 200)
DEBUG: [IPCache] Cached IP: 192.168.1.100
```

---

## 🔌 Connection Pooling Strategy (December 2025)

### Overview

The app uses a unified connection pooling strategy managed by URLSession, with specialized pools for different request types. All artificial throttling limits have been removed to let URLSession's built-in connection management handle concurrency efficiently.

### Architecture

**Unified Connection Management:**
- **URLSession.shared**: Primary connection pool for all HTTP requests
  - Default: ~6 connections per host
  - Automatic connection reuse and lifecycle management
  - Handles images, videos, health checks, and general downloads

**Specialized Pools:**
- **HproseClientPool**: API calls only (`/webapi/` endpoint)
  - 8 clients per URL (configurable)
  - Thread-safe client reuse
  - Separate from HTTP downloads

### Connection Limits by Type

| Request Type | Pool | Limit | Notes |
|--------------|------|-------|-------|
| **API Calls** | HproseClientPool | 8 per URL | RPC client pool, not HTTP connections |
| **Images** | URLSession.shared | ~6 per host | No artificial throttling (removed `imageDownloadGate`) |
| **Videos** | URLSession.shared | ~6 per host | No artificial throttling |
| **Health Checks** | URLSession.shared | ~6 per host | No separate pool (removed `healthCheckSession`) |

### Recent Changes (December 2025)

**Removed Artificial Throttling:**
1. **ImageDownloadGate** - Removed 3 concurrent download limit
   - Images now use `URLSession.shared` directly
   - URLSession manages connection pooling automatically
   - Better utilization of available bandwidth

2. **healthCheckSession** - Removed dedicated 20-connection pool
   - Health checks now use `URLSession.shared`
   - Consistent with other network requests
   - URLSession's default pool is sufficient

**Why These Changes:**
- URLSession already manages connections efficiently
- Multiple layers of throttling were redundant
- Better performance with fewer artificial constraints
- Simpler, more maintainable code

### Implementation Details

**Image Downloads:**
```swift
// OLD (removed):
private let maxConcurrentImageDownloads = 3
private let imageDownloadGate: ImageDownloadGate
return try await self.withImageDownloadSlot { ... }

// NEW (current):
// Direct URLSession usage - no artificial limits
let (tempURL, response) = try await URLSession.shared.download(for: request)
```

**Health Checks:**
```swift
// OLD (removed):
private lazy var healthCheckSession: URLSession = {
    let config = URLSessionConfiguration.default
    config.httpMaximumConnectionsPerHost = 20
    return URLSession(configuration: config)
}()

// NEW (current):
var request = URLRequest(url: baseURL, timeoutInterval: 5.0)
request.httpMethod = "HEAD"
request.cachePolicy = .reloadIgnoringLocalCacheData
let (_, response) = try await URLSession.shared.data(for: request)
```

**HproseClientPool (unchanged):**
```swift
class HproseClientPool {
    private let maxClientsPerURL: Int = 8  // For API calls only
    
    func getClientByIP(for ip: String) -> HproseClient {
        // Reuses existing clients or creates new ones
        // Limits to 8 per URL for API endpoint
    }
}
```

### Benefits

- ✅ **Simpler Architecture**: Fewer custom pools to maintain
- ✅ **Better Performance**: URLSession optimizes connections automatically
- ✅ **Consistent Behavior**: All HTTP requests use same pool
- ✅ **Reduced Complexity**: Removed ~50 lines of throttling code
- ✅ **Efficient Resource Use**: URLSession manages connections optimally

### Total Concurrent Capacity

With the unified approach:
- **API Calls**: 8 clients per URL (HproseClientPool)
- **Media Downloads**: ~6 connections per host (URLSession default)
- **Total**: Efficiently managed by URLSession across all hosts

This provides sufficient capacity for typical usage while preventing connection exhaustion.
DEBUG: [_getProviderIP] Found healthy provider IP: 192.168.1.100 - returning immediately
DEBUG: [IPCache] Cleaned up 3 expired entries
DEBUG: [IPCache] Cache EXPIRED for IP: 192.168.1.100
DEBUG: [IPCache] Invalidated cache for IP: 192.168.1.100
```

---

## 🚨 Error Handling

### Graceful Degradation

1. **Network Failures**
   - Continue with cached data
   - Show user-friendly error messages
   - Smart retry with fresh IP resolution

2. **Cache Misses**
   - Fallback to server-only loading
   - Preserve user experience

3. **Memory Pressure**
   - Automatic cache cleanup
   - Memory warning handling

### User Feedback

```swift
// Offline indicator
if showOfflineIndicator && !networkMonitor.hasAnyConnection {
    HStack {
        Image(systemName: "wifi.slash")
        Text("Offline - Showing cached content")
    }
}
```

## 📱 User Experience Features

### Visual Indicators

- **Offline Mode**: Orange banner with WiFi slash icon
- **Loading States**: Progress indicators for cache/server loading
- **Error Messages**: Context-aware error descriptions

### Performance Optimizations

- **Background Loading**: Server requests don't block UI
- **Smart Preloading**: Priority-based video/asset loading
- **Memory Management**: Automatic cleanup and size limits
- **Server Protection**: No retry mechanisms to prevent overload

## 🔧 Configuration

### Cache Settings

```swift
// TweetCacheManager counts each (tweet ID, cache key) pair as one row.
// After a new row is saved, trim the oldest excess rows by cache time.
// Private tweets, bookmark rows and favorite rows are exempt. Rows do not expire.
private let maxCacheSize = 20_000

// SharedAssetCache
private let maxCacheSize = 20 // Maximum assets
private let cacheExpirationInterval: TimeInterval = 300 // 5 minutes
```

### Network Settings

```swift
// HproseInstance
client.timeout = 300 // 5 minutes for large uploads

// No retry configuration - single attempts only
```

## 🧪 Testing Scenarios

### Network Conditions

1. **No Connection**
   - App loads cached content immediately
   - Shows offline indicator
   - No server requests attempted

2. **Poor Connection**
   - Cache-first loading works
   - Single server attempt (no retries)
   - Graceful timeout handling

3. **Intermittent Connection**
   - Seamless fallback to cache
   - No retry attempts to prevent server overload
   - No data loss

4. **High Latency**
   - Instant cache display
   - Background server sync (single attempt)
   - User can interact immediately

## 📊 Monitoring & Debugging

### Logging

```swift
print("[TweetListView] Loaded \(cacheCount) tweets from cache")
print("[NetworkMonitor] Connection status: \(status), type: \(type)")
print("[TweetListView] Server load failed: \(error)")
```

### Metrics

- Cache hit/miss ratios (both data and IP caches)
- Network request success rates
- Memory usage patterns
- Server load patterns (no retry spikes)
- IP cache statistics (hit rate, expiry rate, size)
- Health check response times (HEAD vs cached)

### IP Cache Monitoring

```swift
// Monitor cache performance
let (candidates, blacklisted) = BlackList.shared.getStats()
print("BlackList: \(candidates) candidates, \(blacklisted) blacklisted")

// IP cache stats (add this method)
let cacheStats = HproseInstance.shared.getCacheStats()
print("IP Cache: \(cacheStats.count) entries, \(cacheStats.hits) hits, \(cacheStats.misses) misses")
print("IP Cache Hit Rate: \(cacheStats.hitRate)%")
```

## 🚀 Best Practices

### For Developers

1. **Always Cache First**: Load from cache before server
2. **Background Updates**: Don't block UI for server requests
3. **Graceful Degradation**: Handle all failure scenarios
4. **User Feedback**: Clear indicators for network status
5. **Memory Management**: Automatic cleanup and limits
6. **Server Protection**: No retry mechanisms to prevent overload

### For Users

1. **Offline Usage**: App works without internet
2. **Fast Loading**: Instant content from cache
3. **Fresh Data**: Background updates when possible
4. **Clear Status**: Know when viewing cached content
5. **Reliable Experience**: No crashes from network issues
6. **Server-Friendly**: App doesn't overload servers

## 🎯 Profile Backend Call Optimization

### Overview

ProfileView has been optimized to eliminate redundant backend calls when users open profile screens. This reduces network traffic and improves responsiveness.

### The Problem

**Before optimization:**
- Opening a profile triggered 2+ `get_user` backend calls
- View lifecycle issues caused duplicate fetches
- `resyncUser()` (long-running operation) ran on every profile view
- Unnecessary server load and slower performance

### The Solution

#### 1. Fixed Double Trigger Issue

**Root Cause:**
```swift
// OLD: Caused double triggering
.task(id: profileRefreshCounter) {
    await refreshProfileData()
}
.onAppear {
    if didLoad {
        profileRefreshCounter += 1  // Triggers .task again!
    }
}
```

**Fix:**
```swift
// NEW: Only fetches once per user
.task(id: user.mid) {
    if !didLoad {
        await refreshProfileData()
        didLoad = true
    }
}
.onChange(of: user.mid) { _, _ in
    didLoad = false
}
```

#### 2. Direct Resync Refresh

`resyncUser()` runs when a profile opens and the profile already has a usable route. Since `resync_user` returns updated user data, ProfileView no longer performs a forced `get_user` immediately before it.

**Implementation:**
```swift
private static var resyncingUserIds: Set<String> = []
private static let resyncStateQueue = DispatchQueue(label: "profile.resync.state")

// Coalesce simultaneous opens of the same profile while resync is in flight.
let shouldStartResync = Self.resyncStateQueue.sync {
    guard !Self.resyncingUserIds.contains(userId) else {
        return false
    }
    Self.resyncingUserIds.insert(userId)
    return true
}
```

**Behavior:**
- **Routed profile open**: `resync_user` only (the response updates the cached user)
- **Missing route or resync fallback**: `get_user` only
- **Simultaneous opens for the same user**: one `resync_user`; later opens skip an extra user fetch while it is in flight

### Results

| Scenario | Before | After | Improvement |
|----------|--------|-------|-------------|
| Routed profile open | `get_user` + `resync_user` | `resync_user` | Removes redundant user fetch |
| Missing route | `get_user` + `resync_user` | `get_user` | Avoids back-to-back user refreshes |
| Simultaneous same-user opens | Multiple user refreshes | One in-flight resync | Prevents duplicate user fetches |

### Benefits

1. **Reduced Network Traffic**: eliminates the pre-resync `get_user` call
2. **Fresh Profile State**: keeps `resync_user` on profile open so server-side state is updated
3. **Better Server Health**: coalesces simultaneous same-user profile opens
4. **Improved UX**: More responsive profile navigation
5. **Battery Efficiency**: Fewer network operations

### Integration with Network Resilience

The profile optimization complements existing network resilience features:

- **Works with `fetchUser` retry logic**: Lifecycle determines WHEN to fetch, `fetchUser` determines HOW
- **Leverages cache**: Returns cached data while refreshing in background
- **Respects blacklist**: Avoids fetching blacklisted users
- **NodePool integration**: Uses optimized IP routing
- **Error handling**: Graceful degradation on network failures

### Testing

To verify the optimization:

1. **Enable debug logging**
2. **Open a routed user profile** → Check logs for `resync_user` without a preceding profile `get_user`
3. **Open a profile with no cached route** → Check logs for `get_user` without an immediate `resync_user`
4. **Open the same profile simultaneously** → Look for `"Skipping user fetch for X - resync already in progress"`

### Documentation

For complete implementation details, see:
- `docs/fixes/PROFILE_BACKEND_CALL_OPTIMIZATION.md` - Comprehensive optimization guide (iOS & Android)
- `docs/FETCHUSER_RETRY_IMPLEMENTATION.md` - Integration with fetchUser retry logic

## 🔮 Future Enhancements

### Planned Features

1. **Predictive Caching**: Preload content based on user behavior
2. **Delta Updates**: Only sync changed content
3. **Compression**: Reduce cache storage requirements
4. **Analytics**: Better monitoring of cache performance
5. **Smart Prefetching**: Intelligent content preloading
6. **Profile Cache TTL**: Implement smart expiration for profile data

### Advanced Network Handling

1. **Connection Quality Detection**: Adaptive request strategies
2. **Bandwidth Optimization**: Compress data for slow connections
3. **Battery Optimization**: Reduce network activity on low battery
4. **Geographic Optimization**: Cache based on location patterns
5. **Server Load Balancing**: Intelligent request distribution

---

*This document is maintained as part of the Tweet-iOS project to ensure robust performance in challenging network environments while being respectful to server resources.*

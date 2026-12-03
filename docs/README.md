# Tweet-iOS

A Twitter-like iOS and macOS application with a UIKit/SwiftUI hybrid architecture, featuring real-time social media, HLS video streaming, and advanced caching. The Mac app uses Mac Catalyst and shares the iOS screens, storage, and backend integration.

## Features

- **Social Media Feed**: Real-time timeline with following and recommendation views
- **Tweet Interactions**: Like, retweet, bookmark, and comment functionality
- **User Profiles**: Complete user profiles with followers/following lists
- **Video Playback**: HLS video streaming with local caching, per-feed autoplay
- **Real-time Chat**: Direct messaging between users
- **Search & Discovery**: Find users and content
- **Offline Support**: Cached content for offline viewing
- **Web3 Node Management**: Tweet limit system encouraging self-hosting

## Architecture

The main feed uses **UITableView with pure UIKit cells** for maximum scroll performance. Detail, profile, compose, and chat screens use **SwiftUI with NavigationStack**.

### Feed Cell Hierarchy (UIKit)
```
TweetTableViewCell
  └── TweetCellContentView
        ├── AvatarUIView
        ├── TweetHeaderUIView
        ├── TweetBodyUIView -> MediaGridUIView -> MediaCellUIView
        ├── TweetActionBarView
        └── EmbeddedTweetUIView
```

### Core Components

- **Hprose RPC**: Backend communication via HproseInstance
- **Core Data**: Local data persistence and caching
- **AVPlayerLayer**: Lightweight video playback (no UIHostingController)
- **Combine**: Reactive property observation in UIKit views
- **NodePool**: Self-healing IP cache for decentralized networking

See [ARCHITECTURE.md](ARCHITECTURE.md) for full details.

## Documentation

**[Documentation Index](INDEX.md)**

### Quick Links

- [Architecture](ARCHITECTURE.md) | [Quick Start](QUICKSTART.md)
- [Video Playback Pipeline](VIDEO_PLAYBACK_PIPELINE.md) | [Upload System](UPLOAD_SYSTEM.md)
- [Memory Management](MEMORY_MANAGEMENT.md) | [Network Resilience](NETWORK_RESILIENCE.md)
- [Chat & Search](CHAT_AND_SEARCH_FEATURES.md) | [Sharing System](SHARING_SYSTEM.md)
- [Debug Build](DEBUG_BUILD_INSTRUCTIONS.md) | [Universal Links](UNIVERSAL_LINKS.md)

## Development

### Requirements

- iOS 18.0+ or macOS 15.0+
- Xcode with Swift 6 support (Mac build verified with Xcode 27.2)

### Setup

1. Clone the repository
2. Install dependencies: `pod install`
3. Open `Tweet.xcworkspace`
4. Build and run (Scheme: `Tweet`)

### macOS

Select **My Mac (Mac Catalyst)** as the destination for the `Tweet` scheme in
`Tweet.xcworkspace`. Both Apple silicon and Intel Macs are supported. CocoaPods
and the vendored FFmpegKit frameworks include Catalyst support; a normal checkout
does not require rebuilding FFmpeg.

For an unsigned local build:

```sh
xcodebuild -workspace Tweet.xcworkspace -scheme Tweet -configuration Debug \
  -destination 'generic/platform=macOS,variant=Mac Catalyst' \
  -derivedDataPath build/Mac CODE_SIGNING_ALLOWED=NO build
```

The app is written to `build/Mac/Build/Products/Debug-maccatalyst/Tweet.app`.
For distribution, select a signing team and archive for Mac Catalyst, then use
Xcode's normal Mac distribution flow. Signing and notarization are separate from
the unsigned build above.

The Mac destination uses Apple's Mac interface idiom, an icon-only sidebar by
default, a bounded reading column, and a native title-bar toolbar. Home, Chats,
Search, and Profile icons have hover labels. Toggle Sidebar Labels in the toolbar
or Navigate menu expands the rail into the resizable labeled sidebar. Composing and Settings use
sized desktop sheets. The Navigate menu exposes Home (Command-1), Chats
(Command-2), Search (Command-F), Profile (Command-4), Back (Command-[), Refresh
(Command-R), and Toggle Sidebar Labels (Command-Option-S). New Tweet is Command-N
and Settings is Command-comma. Page Up and Page Down scroll the visible content
pane by a viewport with a small overlap. Mouse-wheel and trackpad scrolling use
the native scroll views.

Refresh in the toolbar/menu invokes the visible screen's existing pull-to-refresh
operation, including profile and detail recovery. Mac does not instantiate iOS
refresh controls or page dots; the media browser provides previous/next buttons
and a page count. iOS keeps its tab bar, floating feed header, pull gestures, and
page dots.

Photos and videos are selected through the media picker; the iOS camera capture
button is omitted on Mac. Uploads can continue while the app window is in the
background; quitting the app or putting the Mac to sleep can still interrupt
them, with the existing pending-upload retry flow retained.

Mac sandbox permissions are in `Tweet/Tweet-Mac.entitlements`. The network server
permission is required by the local HTTP video playback proxy. The backend and
sync contract are shared with iOS.

### Key Files

- `Sources/Tweet/UIKit/TweetTableViewController.swift`: Feed table view controller
- `Sources/Tweet/UIKit/TweetCellContentView.swift`: Pure UIKit tweet cell
- `Sources/Tweet/UIKit/MediaGridUIView.swift`: Frame-based media grid
- `Sources/Tweet/UIKit/MediaCellUIView.swift`: Image/video/audio cell
- `Sources/Core/TweetCacheManager.swift`: Caching system
- `Sources/Core/HproseInstance.swift`: Backend communication

## License

This project is proprietary software. All rights reserved.

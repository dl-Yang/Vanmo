# Vanmo Architecture

> This document describes the repository as of November 19, 2026. It is based on the current working tree, `project.yml`, `Packages/VanmoCore/Package.swift`, application entry points, runtime data flows, and the existing test suite.
> If this document conflicts with the code, treat `project.yml`, `Packages/VanmoCore/Package.swift`, and the current implementation as the sources of truth.

## 1. System Overview

Vanmo is a cross-platform video player with three products:

- `Vanmo`: the iOS 17+ application.
- `Vanmo-macOS`: the native macOS 14+ application.
- `VanmoCore`: a local Swift Package shared by both applications. It owns domain models, persistence, remote connections, scanning, downloads, subtitles, metadata, and playback infrastructure.
- Shared UI reused directly across targets is strictly listed in `project.yml` (`Vanmo/Shared/Components/MediaTitleLogoView.swift` with optional `titleColor`, `LoadingIndicatorView.swift`, and `VPlayerSubtitleOverlay.swift`).

The project primarily uses Swift 5.9, SwiftUI, SwiftData, Swift Concurrency, Combine, AVFoundation, and VPlayer (Apache-2.0 Swift XCFrameworks + LGPL dynamic FFmpeg). It is not a strict Clean Architecture implementation. A more accurate description is:

1. iOS and macOS have separate platform UI, navigation, and playback adapters.
2. Both applications use MVVM/Store-style `ObservableObject` types for UI state and use-case orchestration.
3. Reusable domain models and infrastructure live in `VanmoCore`.
4. Application entry points inject a SwiftData `ModelContainer`. Root views obtain a `ModelContext` from the environment and pass it to ViewModels and shared services.

```mermaid
flowchart TB
    User[User] --> IOS[iOS SwiftUI App]
    User --> MAC[macOS SwiftUI/AppKit App]

    IOS --> IOSVM[iOS AppState / ViewModels]
    MAC --> MACVM[MacAppState / ViewModels / Stores]

    IOSVM --> CORE[VanmoCore]
    MACVM --> CORE

    IOS --> AVF[AVFoundation]
    IOS --> VP[VPlayer / LGPL FFmpeg]
    MAC --> AVF
    MAC --> VP

    CORE --> DATA[(SwiftData)]
    CORE --> KEYCHAIN[Keychain]
    CORE --> CACHE[Disk Caches and Downloads]
    CORE --> REMOTE[SMB / WebDAV / Cloud Drives / IPTV / Media Servers]
    CORE --> CLOUD[(Optional CloudKit on signed device)]
```

## 2. Repository and Module Boundaries

```text
Vanmo/
├── Vanmo/                       # iOS application
│   ├── App/                     # App entry point, global state, tabs, navigation (floating CatGlassTabBar)
│   ├── Core/                    # iOS player engines, probe bootstrap, subtitle UI
│   ├── Features/                # Library / Browser / Player / Search / Settings / Downloads
│   ├── Shared/                  # iOS Theme (CatDesignTokens), CatUIComponents, extensions, UIKit OAuth bridge
│   └── Resources/               # Info.plist, assets (incl. Black Cat SVG imagesets), Lottie resources
├── VanmoMac/                    # macOS application
│   ├── App/                     # App entry point, routing, window coordination
│   ├── Player/                  # macOS AVPlayer/VPlayer, cinema HUD, 3-tab track drawer, player window
│   ├── Metadata/                # macOS VPlayer media-probe & thumbnail bridge
│   ├── UI/                      # DesignSystem (MacDesignTokens), Components (MacCatUIComponents), Library / Browser / Search / Settings / Detail
│   ├── Shared/                  # AppKit OAuth bridge and platform extensions
│   └── Resources/               # Info-Mac.plist, assets (incl. Black Cat SVG imagesets & 1024×1024 AppIcon), Lottie resources
├── Packages/VanmoCore/          # Cross-platform domain and infrastructure package
│   ├── Sources/VanmoCore/
│   └── Tests/VanmoCoreTests/
├── scripts/                     # Build and static architecture checks
├── docs/                        # Durable product, design, plan, quality, and operating knowledge
├── project.yml                  # XcodeGen source of truth
├── Vanmo.xcodeproj/             # Generated and committed Xcode project
├── init.sh                      # Dependency resolution and repository baseline checks
├── run_device.sh                # Build, install, and launch iOS/macOS apps
└── build_ipa.sh                 # Archive and export the iOS Release build
```

Boundary rules:

- `VanmoCore` must not depend on UIKit, AppKit, or SwiftUI.
- iOS UI belongs in `Vanmo/`; macOS UI belongs in `VanmoMac/`.
- Platform player engines remain outside `VanmoCore`. The package exposes common playback types, format detection, prefetching, and playback URL resolution.
- Target definitions, dependencies, resources, compilation conditions, and entitlements must be changed in `project.yml`, followed by `xcodegen generate`. Do not edit `project.pbxproj` by hand.
- The macOS target directly reuses only `Vanmo/Shared/Components/MediaTitleLogoView.swift`, `LoadingIndicatorView.swift`, and `VPlayerSubtitleOverlay.swift`; the rest of the application UI is platform-specific.

### 2.1 Documentation Boundaries

- `docs/` is the sole Harness system of record for product intent, design decisions, execution plans and progress, quality, reliability, security, frontend standards, SOPs, and maintained references.
- Active plans record unfinished execution state and evidence. Completed plans preserve outcomes, `QUALITY_SCORE.md` owns quality history, and the tech-debt tracker owns confirmed deferred work.
- Start at `AGENTS.md`, then read `ARCHITECTURE.md`, `docs/QUALITY_SCORE.md`, and `docs/PLANS.md`. Follow the active-plan index and relevant product spec before opening detailed reliability, security, frontend, design, SOP, or reference material.
- [`docs/PLANS.md`](docs/PLANS.md) defines durable planning and archival policy. [`docs/exec-plans/active/index.md`](docs/exec-plans/active/index.md) and [`docs/product-specs/index.md`](docs/product-specs/index.md) provide current discovery routes.

## 3. Build Targets and Dependencies

### 3.1 Platforms and Targets

| Target / Product | Platform | Minimum Version | Entry Point |
|---|---|---:|---|
| `Vanmo` | iOS | 17.0 | `Vanmo/App/VanmoApp.swift` |
| `VanmoDownloadWidget` | iOS app extension | 17.0 | `VanmoDownloadWidget/VanmoDownloadWidget.swift` |
| `Vanmo-macOS` | macOS | 14.0 | `VanmoMac/App/VanmoMacApp.swift` |
| `VanmoCore` | iOS / macOS | 17.0 / 14.0 | `Packages/VanmoCore/Package.swift` |

`project.yml` and `Package.swift` define the current deployment targets.

### 3.2 Dependencies

- Both apps depend on `VanmoCore`, `VPlayerBinary` (`VPlayer` XCFramework product), Kingfisher, and Lottie.
- The iOS target also declares direct dependencies on SWXMLHash, SMBClient, and YandexLoginSDK 3.2.0 (iOS-only, UIKit-based; macOS has no equivalent SDK).
- `VanmoDownloadWidget` is an iOS WidgetKit extension embedded in `Vanmo`. It renders the download Live Activity only. Shared `DownloadLiveActivityAttributes` and `DownloadLiveActivityIntents` are compiled into both targets; the widget does not import `VanmoCore`. Expanded pause / resume / cancel reach `DownloadManager` through an app-registered relay. Lock-screen taps use `vanmo://downloads`.
- `VanmoCore` itself depends on SWXMLHash, SMBClient, and Citadel.
- System frameworks include SwiftUI, SwiftData, AVFoundation, AVKit, Network, and Security. iOS also uses UIKit; macOS uses AppKit.
- FFmpeg decoding is provided by `VPlayer` as LGPL-2.1-or-later dynamic frameworks (with statically linked BSD-2 `libdav1d`), with zero GPL dependencies (`--disable-gpl --disable-nonfree`) and no `libsmbclient`. The app targets do not define `FFMPEG_ENABLED` and do not build a standalone FFmpeg.

### 3.3 Debug and Release Differences

- `CLOUDKIT_SYNC_ENABLED` is defined for VanmoCore and for iOS/macOS Debug and Release app configurations. Personal-team fallback files `Vanmo.entitlements` and `Vanmo-Mac.entitlements` still omit iCloud.
- Debug and Release use `Vanmo-Cloud.entitlements` and `Vanmo-Mac-Cloud.entitlements` (`iCloud.com.vanmo.app`). Signed Debug on a physical device or Mac can exercise real CloudKit; a Simulator Debug launch cannot.
- Real CloudKit still requires a paid Team, an iCloud account on the device, and that container bound to both `com.vanmo.app` and `com.vanmo.app.mac`.

### 3.4 Privacy Manifests

iOS, macOS, and `VanmoCore` each ship `PrivacyInfo.xcprivacy`. The files declare no tracking, the Required Reason APIs used by first-party code (User Defaults and File Timestamp), and the CloudKit plus online-subtitle data types. They do not cover third-party package binaries. The durable privacy rules live in [`docs/SECURITY.md`](docs/SECURITY.md).

## 4. iOS Application Architecture

### 4.1 Entry Point and Dependency Injection

`VanmoApp` performs the following global setup:

- Locks the interface language for the process from `AppLanguagePreference`.
- Installs `UIKitOAuthPresentationContextProvider`.
- Activates YandexLoginSDK and, on success, registers `YandexLoginAuthenticator` as the `.yandexDisk` entry in `OAuthCoordinator.externalAuthenticators`. `ContentView` forwards `onOpenURL` and web-browsing `NSUserActivity` to the SDK first.
- Removes orphaned prefetch temporary files.
- Registers the VPlayer media-probe and thumbnail providers (`MediaProbeBootstrap`).
- Registers the iOS background scan task.
- Registers OpenSubtitles, Shooter, and SubHD providers with `OnlineSubtitleService`.

The app creates and injects:

- `AppState`
- `ConnectionsViewModel`
- `CloudSyncCoordinator.shared`
- `DownloadManager.shared`
- `DownloadHeroController.shared`
- The SwiftData container returned by `ModelContainerFactory.makeSharedContainer()`

There is no dependency-injection framework. SwiftUI environment objects, local `@StateObject` instances, and a small number of shared singletons provide dependency ownership.

### 4.2 Navigation

`ContentView` uses four tabs:

- Library: `LibraryView`
- Files and connections: `ConnectionsView`
- Search: `SearchView`
- Settings: `SettingsView`

Each tab owns a separate `NavigationStack`. The settings path is stored in `AppState.settingsPath`, preserving nested navigation when a theme change recreates `ContentView`.

Playback is driven by `AppState.currentPlayingItem` and `isPlayerPresented`, and can also promote an active Home inline-preview `PlayerViewModel` (`AppState.promotedPlayerViewModel`) into `LandscapePlayerPresenter` without tearing down the underlying `AVPlayerEngine` / `VPlayerEngine` or `PrefetchProxy` session. `PlayerPresentationModifier` installs a zero-size UIKit presentation anchor, and `LandscapePlayerPresenter` presents `PlayerView` in a dedicated full-screen `LandscapePlayerHostingController`. On iPhone, that controller and the app-delegate mask request a real landscape scene. Entering landscape and restoring portrait temporarily disable UIKit animations and use request generations so a stale orientation callback cannot re-enable animation during a newer transition. Close places a black, window-sized transition cover above the player; its centered snapshot keeps the original landscape dimensions while the scene restores portrait, preventing aspect-ratio distortion and hiding the live controller. The host then dismisses and the cover fades away. iPad preserves its current orientation and native multi-orientation layout.

`AppState` owns:

- The selected tab.
- The currently playing item and player presentation state.
- The settings navigation path.
- A favorite-change counter that preserves cross-tab notifications while views are not mounted.

### 4.3 Startup and Lifecycle

`ContentView.task`:

1. Injects the environment `ModelContext` into the connections ViewModel and download manager.
2. Restores and resumes the download queue.
3. Restores security-scoped local-folder access and attempts automatic reconnection.
4. Performs an application-launch cloud synchronization pass.

When the app enters the foreground, it resumes downloads, performs synchronization, and reloads saved connections. When it enters the background, it suspends the download queue.

### 4.4 iOS Features

- `Features/Library`
  - `LibraryViewModel` combines local SwiftData media, scanned libraries, and live Emby/Jellyfin home data.
  - It provides continue-watching, favorites, collection previews, filters, detail navigation, and episode hierarchy.
  - `HomeCollectionCache` stores server folders and previews to reduce cold-start gaps and duplicate requests.
- `Features/Browser`
  - `ConnectionsViewModel` manages connection CRUD, Keychain credentials, OAuth, local bookmarks, directory browsing, scanning, and media-server synchronization.
  - `ScanCoordinator` publishes scan progress and pause, resume, and cancellation controls.
- `Features/Player`
  - `PlayerViewModel` orchestrates playback URL resolution, prefetching, dual engines, subtitles, chapters, episode switching, progress persistence, and Emby playback reporting. On iOS it also publishes the title, artwork, elapsed time, and rate to `MPNowPlayingInfoCenter`, and handles lock-screen and Control Center play, pause, 15-second skip, and scrub commands until playback stops.
- `Features/Search`
  - `SearchViewModel` searches both the local SwiftData library and remote connections, persisting recent search history locally via `UserDefaults`.
  - Remote searches are limited to four concurrent sources. Media servers use server-side search when available; file services use bounded recursive search.
- `Features/Settings`
  - Settings cover iCloud sync, playback, audio, subtitles (including OpenSubtitles & `SubtitleOutlineWeight` styling), library/scan, metadata cache, appearance (Follow System / Day / Night + interface language), storage/downloads, and reset controls across dedicated subpages (`SettingsView.swift` & `SettingsSubpages.swift`).

## 5. macOS Application Architecture

### 5.1 Scenes and Global Objects

`VanmoMacApp` locks the interface language, then configures the AppKit OAuth provider, prefetch cleanup, media probing, and online subtitle providers. It creates:

- `MacAppState`
- `MacLibraryViewModel`
- `MacConnectionsViewModel`
- `MacSearchViewModel`
- `CloudSyncCoordinator.shared`
- `DownloadManager.shared`
- `MacDownloadHeroController.shared`
- The shared SwiftData container

The app declares:

- A main `WindowGroup` containing `VanmoMacRootView`.
- A dedicated downloads `Window` (`id: "downloads"`), styled with the Black Cat glass theme and disk storage bar.
- A native `Settings` scene hosting an immersive `720×540` borderless-titlebar window (`MacSettingsWindowAccessor` stripping the top toolbar chrome) with five top icon tabs (`General & Sync`, `Playback`, `Subtitles`, `Appearance`, `Cache`).
- A `MenuBarExtra` for basic playback control.
- A playback command menu with keyboard shortcuts.

### 5.2 Routing and Main Window

macOS does not use the iOS tab structure. `MacAppState` owns an explicit `MacContentRoute`:

- Library Home, Favorites, and History (`Continue Watching`)
- Collection Folder, Scanned Library, Emby Folder, and Show Detail
- Connection Browser
- Direct Links (Open URL)
- Search

`VanmoMacRootView` combines a custom vibrancy sidebar (`MacSidebarView` with `⌘F` cat-ear search, `LIBRARY` navigation, protocol-badge `CONNECTIONS` rows with `MacCatEyeStatus` / standby indicators and `+ ▾` menu, and `Settings ⌘,`) with a dual-theme content area (Night `#121316` + `#FFB547` and Day `#FAF7F2` + `#E5DEC9`, synchronized via `preferredColorScheme`). `MacLibraryHomeView` leads with an edge-to-edge immersive `MacContinueWatchingHeroPager` (up to 5 watch-history pages, hidden when watch history is empty, with `MediaTitleLogoView`, page indicators/arrows, muted 1.5s dwell `MacHomeInlinePreviewController` playback with zero-PiP isolation, and seamless single-engine promotion to `MacPlayerWindowController` via `MacAppState.playPromotingInline`) above `Recently Added`, preserved folder bookmarks, and server/scanned library rows; `MacFavoritesListView` and `MacCollectionFolderListView` provide `4K` and `Unwatched` filter pills; `MacSearchViewModel` persists recent searches (`search.recentQueries`); `MacConnectionsBrowseView` uses a 4-column grid, inline directory filter, and top scan progress pill (`MacScanSyncBanner`); `MacAddConnectionView` presents a `540×600` centered modal preserving all 22 protocols plus a Direct URL jump. Library root views remain mounted and switch through opacity and hit testing to preserve scroll positions and Kingfisher's in-memory cache. Detail content (`MacMediaDetailView`) is presented as an overlay with a 5-second multi-backdrop carousel hero, 4-action row (moving mark-watched and share into the `...` menu), 16:9 episode cards with watched/in-progress badges, collections, cast, and `MEDIA SPECIFICATIONS` chips.

`MacAppState` coordinates:

- Sidebar state, filters, view mode, and appearance.
- Route context and back navigation.
- In-memory media cleanup before deleting a connection.
- Favorite and watch-history change signals.
- The independent player window and its dependencies.

### 5.3 Independent Player Window

The macOS player is not presented as a sheet inside the main window. `MacAppState.play` creates a `MacPlayerWindowController`, which hosts `MacPlayerView` in an `NSWindow` through `NSHostingView`.

Closing the window, invoking the close command, or switching to another item converges on one cleanup path:

- Save playback progress.
- Stop media-server playback reporting.
- Stop AVPlayer or VPlayer.
- Unregister the prefetch session.
- Notify the home and history views.

This window lifecycle is one of the largest platform differences between iOS and macOS.

### 5.4 macOS ViewModels and Stores

- `MacConnectionsViewModel` mirrors the iOS connection flow and adds local-file readability checks. Drag-and-drop playback is coordinated by `VanmoMacRootView` and `MacLocalFilePlayback`.
- `MacLibraryViewModel` adds desktop-specific home-cache, refresh coalescing, and redraw-suppression behavior.
- `MacMediaDetailStore` consumes the shared progressive detail loader. Cache, detail, seasons, and collections publish into component-scoped observable state as they finish; generation checks prevent stale async results from overwriting the active detail.
- `MacSearchViewModel` owns desktop search state.
- `MacSettingsViewModel` drives the native settings window.

## 6. VanmoCore

`VanmoCore` is the shared domain and infrastructure layer. It is not a stateless domain-only package: it includes SwiftData models, shared services, file-system caches, network implementations, and several observable coordinators.

### 6.1 Models

Key models:

- `MediaItem`: media identity, metadata, playback state, source, remote version, probe results, audio tracks, subtitle preferences, `isInLibrary` (default `true`; Files-browser plays of unscanned videos and direct links set `false` so they stay out of library home/history and scanned rows while keeping local resume progress), optional server `contentRating`, optional `seriesPosterURL` (with `portraitPosterURL` preferring series portrait art for `.tvEpisode` items), and probed or server-supplied video dimensions.
- `RemoteFile` and `ServerMediaItem`: Sendable transport models for file services and media servers. `ServerMediaItem` can carry optional `contentRating`, `videoWidth`, `videoHeight`, `videoCodec`, `videoBitDepth`, `bitRate`, `dynamicRange`, `audioTracks`, and `backdropURLs` (multiple backdrops) from Emby, Jellyfin, or Plex; `EpisodeInfo` similarly carries per-episode `lastPlaybackPosition`, `isWatched`, and stream technical metadata. Emby/Jellyfin listings also fill `RemoteFile.posterURL` / `backdropURL` (item image, else series poster / parent backdrop) and server `playbackPosition` / `runtime` / `isPlayed`; these URLs carry `api_key`, stay in memory, and are never logged.
- `SavedConnection`: non-sensitive remote connection configuration. Passwords and OAuth tokens are stored separately.
- `PlaybackRecord`: local playback-history snapshot.
- `FolderBookmark`: a remote directory selected for synchronization.
- `CloudMediaState`: the minimal progress and favorite state synchronized across devices.
- `ConnectionTombstone`: a per-device CloudStore hide marker for a `SavedConnection`. Other devices ignore tombstones that are not theirs.
- `ScanJobRecord`: persistent scan status and progress.

### 6.2 Persistence and Scanning

`ModelContainerFactory` splits SwiftData into two configurations:

| Store | Models | CloudKit |
|---|---|---|
| `LocalStore` | `MediaItem`, `PlaybackRecord`, `ScanJobRecord` | Never enabled |
| `CloudStore` | `SavedConnection`, `FolderBookmark`, `CloudMediaState`, `ConnectionTombstone` | When `CloudSyncPreferences.isEnabled` is true, launch uses `.private("iCloud.com.vanmo.app")`. A throwing create falls back to `.none`; an unreadable store is deleted once and recreated locally |

The full media catalog is never uploaded to CloudKit. Only connections, folder bookmarks, and minimal media state are synchronized. Media-server progress and favorites can be excluded through flags on `MediaItem`, allowing the server to remain authoritative.

CloudStore models must stay CloudKit-compatible: every persisted property is optional or has a default, relationships stay optional, CloudKit does not allow unique constraints (`CloudMediaState.mediaKey` is matched in code, not by `@Attribute(.unique)`), and enums are stored as raw strings. SwiftData persists a `Codable` enum as a composite attribute (`NSCompositeAttributeType`); CloudKit rejects that type, so `SavedConnection.type` is a computed wrapper over `typeRawValue`.

`VanmoSchemaV1` (`Schema.Version(1, 0, 0)`) lists the current models, and `VanmoSchemaMigrationPlan` has no stages. The next non-additive change adds a later version and a lightweight stage. Custom stages stay unused because CloudStore can attach CloudKit. Additive field changes still use SwiftData lightweight evolution. When iCloud sync is enabled, launch attaches CloudKit to CloudStore. A CloudStore that was first created with `cloudKitDatabase: .none` cannot start mirroring in place: opening that same file with `.private` can create `com.apple.coredata.cloudkit.zone` while leaving the Private Database empty. Launch therefore snapshots CloudStore models, opens a new `CloudStore-ck3` file under `.private`, restores the snapshot (keeping `SavedConnection.id` so Keychain `conn_<id>` still matches), and deletes the previous CloudStore files only after that restore succeeds. Generation `2` replaced the composite `SavedConnection.type` with `typeRawValue`. Generation `3` recreates the CloudKit-backed file after a Development-environment reset so local mirroring metadata is not reused against a wiped zone. `LocalStore` is left in place. A TestFlight `1.0.0 (3)` crash showed `CKContainer(iCloud.com.vanmo.app)` asserting on a background thread when the container was unbound; Swift `do/catch` cannot recover that assert. If ModelContainer creation throws, the factory logs and retries the same stores with `.none`. If the on-disk LocalStore or CloudStore still cannot be opened, it deletes those two store files and retries once locally. A second local failure can still `fatalError`. Changing the sync toggle still requires an app restart; there is no hot-swap of `ModelContainer`.

Scanning has two layers:

- `ScanCoordinator` is a `@MainActor ObservableObject` responsible for task lifecycle, UI progress, pause/resume/cancel operations, and `ScanJobRecord`.
- `MediaScanner` is an actor responsible for concurrent directory traversal, incremental comparison, batched saves, pruning missing items, NFO parsing, and collecting media-probe candidates.

Scan results are sent to `MediaProbeQueue`, which fills technical metadata such as codec, dimensions, and dynamic range via `VPlayerMediaProbeProvider` (`VPlayer.probe`). `VideoThumbnailQueue` then fills missing `posterURL` values with a local JPEG under Application Support using `VPlayerVideoThumbnailExtractor` (`VPlayer.extractThumbnail`). For `smb://`, `ftp://`, and `sftp://`, both probe and thumbnail extraction adapt `RemoteRandomAccessReader` to `VPlayerTypes.ByteSource` (`VPlayerByteSourceAdapter`) instead of `libsmbclient`; for HTTP(S) with `StreamingRequestHeaders`, `MediaProbeQueue` forwards resolved headers via `NetworkConfiguration` and `VideoThumbnailQueue` registers `PrefetchProxy` (skipping raw HTTPS opens if registration fails). Baidu Netdisk uses `filemetas thumb=1` (`thumbs.url3/url2/url1/icon`) and skips keyframe extraction; play opens the ephemeral `dlink` with `User-Agent: pan.baidu.com` and does not Range-probe it through `PrefetchProxy`. Presenting the player pauses the cover queue; dismissing it resumes. Those JPEG files stay on-device in LocalStore and are not CloudKit-synced.

The Files browser on both platforms matches each listed video to a local `MediaItem` by `(sourceConnectionId, serverId == RemoteFile.path)` through `FileBrowserLibrary`. Because Box, OneDrive, and Google Drive encode a directory as an opaque `/item/{id}` path, both platform view models keep a `directoryDisplayNames` map populated from the tapped `RemoteFile.name` and from a folder bookmark's title; the iOS header and the macOS breadcrumbs resolve the current directory through that map instead of deriving a title from the path's last component. The scanner also stores the raw `RemoteFile.path` in `serverId`, so a later scan updates the same row. `FileCoverResolver` orders card artwork as library poster, server poster, library backdrop, server backdrop, then the `VideoThumbnailQueue` keyframe (never for Emby/Jellyfin), then a default glyph. Card progress prefers local `MediaItem` progress over server `UserData`. Playing from Files reuses that `MediaItem` or inserts the candidate into LocalStore with `isInLibrary = false` so file-card progress persists while staying out of library home/history and `ScanLibraryQueries.hasMediaItems`; a subsequent scan promotes matching rows to `isInLibrary = true`. File-type connections persist only the `vanmo://playback` placeholder (resolved URLs can embed credentials or expire) and the player resolves it as for library playback; media-server rows keep the server stream URL as the scanner does and opt out of CloudKit progress and favorite sync. No row is inserted while a scan is active. The player fills a missing `MediaItem.duration` when it saves progress.

File-based connections (`requiresManualDirectorySync`) run an automatic `shallowRoot` scan on first connect (`depth 0` + `depth 1`, with `allowSeasonFolderProbe = true` probing one extra level into season subfolders of top-level show folders without pruning deeper items). Subsequent reconnects with existing local items stay connect-only (`resumeCovers` when posters are missing). Users can also invoke manual library sync (`ManualLibrarySyncService`, `ManualLibrarySyncSheet`, `MacManualLibrarySyncSheet`) from the browser toolbar, sidebar, or context menu to cross-folder select videos and/or folders. Both automatic scanning and unmerged manual sync classify only strict `Show (optional year)/Season/video` hierarchies as `.tvEpisode` (grouped by the show root directory via `ScannedShowGrouping`) and import all other videos as `.movie` without filename-based episode clustering. Manual merge combines selected videos into a single Season 1 TV show (`manual-tv:<lowercased-title>` stored in `MediaItem.seriesId`). Merged episodes skip per-episode Wikidata/Fanart lookup and retain their filename and video frame cover (or Baidu Netdisk official thumbnail); only the final confirmed show title triggers one TV-show metadata lookup whose poster/logo/backdrop/overview apply without overwriting episode `posterURL`. Repeat sync reuses the same selector incrementally: matching the same connection and normalized show title replaces that show's episode list (add/remove/reorder), leaving unselected items untouched and skipping metadata fetches for same-path items that already have resolved metadata. Tapping a manually merged show routes to the full `MediaDetailView` / `MacMediaDetailView`. `ScannedShowGrouping` keys manual merged shows by `connectionId + seriesId + showTitle` so cross-folder episodes group into one show. Media servers and IPTV follow service-specific flows.

### 6.3 Remote Connection Abstraction

File-based services implement `RemoteFileService`, which defines:

- Connect and disconnect
- Directory listing
- Playback URL resolution
- Download

`MediaServerService` adds paged streaming synchronization. Services that support server-side search implement `MediaSearchProviding`.

`RemoteServiceCapabilities` describes:

- Single-shot or paged listing
- Playback URL persistence strategy
- Full-rescan or server-delta synchronization
- Range-read and server-search support
- Directory concurrency and request-rate limits

`RemoteServiceFactory` currently maps connection types as follows:

- Concrete service classes: Local Folder, SMB, FTP, SFTP, WebDAV/AList/fnOS, Baidu Netdisk, Google Drive, OneDrive, Box, pCloud, Yandex.Disk, IPTV, Emby, Jellyfin, and Plex. Plex signs in through plex.tv PIN authorization (a four-character code entered at `plex.tv/link`; no password is sent), discovers the account's servers through `/api/v2/resources`, and probes `/identity` across the returned LAN, WAN, and relay connections (plain `http` only on the LAN) before saving the first reachable endpoint as the connection host. Connect uses only that saved endpoint and does not rediscover when the network changes. Baidu listing uses official `categorylist` (`category=1`, `recursion=0`, `show_dir=1`, `start`/`cursor`) so scan and Files only see videos and folders in the current directory; `method=list` `page+limit` is not used. Box lists `folders/{id}/items` with `fields` and offset paging, encodes the item id in `RemoteFile.path` as `/item/{id}` (root is folder `0`), and resolves playback or download by intercepting the `302` `Location` of `files/{id}/content` into a short-lived anonymous `dl.boxcloud.com` link.
- Explicitly unsupported placeholders: the removed Aliyun Drive type, 115, Quark Drive, and MEGA.
- FTP is a real RFC 959 client (`PASV`/`EPSV`, `MLSD`/`LIST`, `REST`/`RETR`) with prefetch `source=ftp`. SFTP is a password-authenticated Citadel client (SSH + SFTP subsystem) with prefetch `source=sftp`. First-version host-key policy accepts any server key. SSH public-key and known-hosts UI are not implemented.
- NFS, DLNA, and other types without dedicated implementations fall back to a generic HTTP placeholder.
- SMB uses `kishikawakatsumi/SMBClient` via the MIT-licensed [PR #234](https://github.com/kishikawakatsumi/SMBClient/pull/234) fork revision `d8baadc`, which sits on the already-used `66eafaa` signing commit. `SMBService` normalizes `smb://` / UNC hosts and `DOMAIN\user` accounts, negotiates SMB 2.02, 2.10, 3.0, 3.02, and 3.1.1 with signing required, and retries an IPv4 target via reverse DNS, then `_smb._tcp` `.local` only after those hosts fail to log in. A working IP does not wait for the Bonjour lookup. 3.1.1 sessions can wrap messages with AES-GCM when the server requires encryption. 3.0/3.02 AES-CCM encryption is not implemented. Share listing probes tree connect, hides IPC / `*$` / access-denied entries, and falls back to a configured share when `IPC$` enumeration fails. A guest-downgraded session that cannot open the configured share is treated as a Mac File Sharing NTLM-hash gap, not a successful browse.

`ConnectionType.availableConnectionTypes` therefore represents UI-visible choices, not a guarantee that every protocol is production-ready.

Credential boundaries:

- Connection passwords are stored through `KeychainManager`, primarily under `conn_<UUID>` keys.
- OAuth credentials are stored through `OAuthCredentialStore`.
- `OAuthCoordinator.authenticate(type:)` delegates to an app-registered `OAuthExternalAuthenticator` when one exists for the type; otherwise it runs `ASWebAuthenticationSession`. Yandex.Disk uses this split: iOS signs in through YandexLoginSDK (Yandex app or SDK web flow, access token only, no refresh token), macOS uses the shared PKCE authorization-code flow with `vanmo://oauth/yandexDisk`. Neither platform embeds a Yandex client secret. The shared flow uses an ephemeral browser session for every provider except Yandex.Disk, because Yandex social sign-in does not return to the consent page and only a persistent session lets a retry reach it. OneDrive uses the shared PKCE flow on both platforms with a Microsoft Entra public client (application ID from `Local.xcconfig`, redirect `vanmo://oauth/oneDrive`, scopes `Files.Read.All offline_access`, no client secret). Graph listing and item metadata are read with the delegated Bearer token; playback and download resolve `@microsoft.graph.downloadUrl` pre-signed links per request, so the catalog keeps only lazy `vanmo://playback/...` placeholders. Box has no PKCE support, so it is the only OAuth drive on the client-secret path: the authorization-code flow uses redirect `vanmo://oauth/box` and requests `root_readwrite` (in the 2026-11-01 iOS Simulator walk a read-only token returned `403` on content download, so the app requests the read-write scope; Vanmo still only calls read endpoints), and the app client secret is never committed. All OAuth credentials come from the git-ignored `Local.xcconfig`: `Config/Secrets.xcconfig` (every value empty) includes it into both app targets, the app `Info.plist` exposes them as `VanmoOAuthCredentials` through `$(VANMO_*)` references, and `OAuthProviderConfiguration` reads the main bundle at runtime, so a clean checkout and the unit-test process see no credentials and keep those login controls disabled. Box rotates the refresh token on every refresh and invalidates the previous one, so `OAuthCoordinator` coalesces concurrent refreshes per connection through `OAuthRefreshSingleFlight` and persists the rotated token returned by the token endpoint.
- Plex authorization produces an `X-Plex-Token` through the plex.tv PIN flow. The token is stored per connection through `KeychainManager` under `conn_<UUID>_plex` and read back with `ConnectionConfig.connectionId`. Connecting also mirrors it into the legacy global `plex.token`/`plex.baseURL` slot that the Plex detail, episode, intro-marker, and playback-quality readers still consume, so two Plex servers on one device share that mirror. The pre-PIN password flow (`conn_<UUID>` plus plex.tv `users/signin`) stays only as a fallback for rows saved before the PIN flow.
- `SavedConnection` stores only non-sensitive configuration.
- Local folders use security-scoped bookmarks to restore access across launches.

### 6.4 Playback URLs and Prefetching

Scanning persists catalog URLs in the `vanmo://playback/...` form instead of storing expiring or credential-bearing URLs. Before playback or technical probing:

1. Resolve the `SavedConnection` through `sourceConnectionId`.
2. Load credentials from Keychain or OAuth storage.
3. Create and connect the matching `RemoteFileService`.
4. Use `PlaybackURLResolver` to obtain a currently valid URL.
5. Optionally register remote HTTP(S) content with `PrefetchProxy`. Any `.m3u8` / `.m3u` playlist bypasses the proxy (`PrefetchConfig.isPlaylist`), because the proxy caches byte ranges of a single file.

`PrefetchProxy` is an actor-managed local HTTP Range proxy:

- It listens on a random `127.0.0.1` port.
- Each item receives a token and a `PrefetchSession`.
- `RemoteFetcher`, `RangeCache`, and temporary files handle remote Range requests and caching.
- Response preparation remains actor-isolated, but each `NWConnection` reads and sends its body outside `PrefetchProxy` actor isolation so an abandoned long response cannot block a newer seek request. HTTP uses the established 16-chunk pipeline by default (Debug can compare 4/8/16 through `VANMO_PREFETCH_PIPELINE_DEPTH`); actor-backed SMB, FTP, and SFTP sources use one in-flight chunk. Upstream HTTP chunk reads require a matching `206 Content-Range`; an ignored Range response is rejected instead of being cached as a 256 KiB slice. Session unregister cancels in-flight reads and waits at most `PrefetchConfig.cleanupDrainTimeout` (3 s) for them and the byte-source close, then removes the temporary cache. After a timeout the source close continues in the background, so an old SMB/FTP/SFTP connection can briefly overlap the next session; a closing session rejects late cache writes.
- Header providers come from `StreamingRequestHeaders` and inject dynamic credentials such as Google Drive bearer tokens and the Baidu Netdisk User-Agent. Play, probe, and Google/Baidu cover extraction share that helper. When prefetch registration fails or is bypassed (official download links), `VPlayer` extracts `User-Agent` into `NetworkConfiguration.userAgent` (preventing duplicate `Lavf` + custom UA headers), passes remaining headers via `NetworkConfiguration(headers:)`, and disables HTTP `persistentConnection` for official download links. Placeholder `vanmo://playback/...` resolution failures surface directly as playback errors instead of forwarding the placeholder URL to the engine.
- `smb://`, `ftp://`, and `sftp://` registrations use protocol-specific byte sources (`SMBPrefetchByteSource`, `FTPPrefetchByteSource`, `SFTPPrefetchByteSource`). Both iOS and macOS play `smb://`, `ftp://`, and `sftp://` through the localhost prefetch proxy (with zero GPL `libsmbclient` dependency).

### 6.5 Downloads

`DownloadManager` is a `@MainActor` singleton:

- It persists download snapshots and `.part` files.
- It restores unfinished downloads after relaunch.
- A single worker currently consumes the queue serially.
- Local files use chunked copying.
- SMB, FTP, and SFTP use resumable downloads.
- HTTP(S) uses 4 MiB Range chunks and handles refreshed URLs after 401/403 responses as well as 200, 206, and 416 responses.
- Completed files are moved through a temporary destination into the default or security-scoped custom directory.

`DownloadRequest.postUrl` is presentation artwork for the download row and can be an episode backdrop. Episode requests separately persist `seriesPosterURL` so navigation to series detail does not reinterpret that backdrop as a portrait poster. Legacy requests resolve the stored series or metadata enrichment and leave the poster empty rather than promoting a backdrop.

The queue is suspended and resumed with application lifecycle changes.

Direct links (Open URL) need no `SavedConnection`. `DirectLinkLibrary` stores a pasted `http(s)` link as a LocalStore `MediaItem` with `sourceConnectionId == nil` and both cloud-sync flags off, so playback progress and the home history row reuse the normal player write-back while nothing reaches `CloudMediaState`. Links with embedded credentials are rejected before storage. `DownloadManager` downloads a connection-less `http(s)` `sourceFileURL` through the same Range / `.part` path with an identity refresh, and `DownloadRequest.sourceKey` uses the full `absoluteString` for non-file sources. `DirectLinkListModel` is the shared observable list state; iOS `DirectLinkView` and macOS `MacDirectLinkView` stay platform-specific.

iOS maps `DownloadManager.tasks` through `DownloadActivityPresentation`. The `Vanmo` `App` scene, `ContentView`, Settings, and media detail do not subscribe to per-tick progress or hero frames, so TabView and the player do not remount when a download starts. Only the island overlay, notch status bar, fallback bar, and the detail download button observe `DownloadManager`. While the app is active on a Dynamic Island device, ActivityKit is requested alongside the in-app overlay. A 2026-09-17 operator walk confirmed the system island does not steal Compact/Expanded hits, and requesting in the foreground lets the scene absorb into the hardware island on background. The foreground overlay uses an explicit `hidden | flying | compact | expanded` mode. Compact matches LibraryHome `569:38` (262×41 artwork, title, status, trailing ring). Compact paused matches `572:14` (ring hidden, pause icon resumes). Expanded matches `570:259` (poster, title, status • percent, bar, bytes, pause pill). Compact and Expanded share one pure-black blob. Compact→Expanded uses a system-island spring; Expanded→Compact is critically damped so the blob cannot shrink below the hardware island. The flying capsule grows from the island top, not its center, so the Compact handoff does not jump. Compact tap expands; a press outside Expanded collapses. Compact has no pause button; Expanded pause/resume and the Compact pause-icon resume call the same `DownloadManager` APIs as Live Activity intents and read `task.status` only. Appear runs only on `hidden → compact`. Pause/resume never changes mode. Detail enqueue flies a material capsule to the hardware island, aligns, then morphs once to Compact; `restoreAndResume` and Reduce Motion skip the flight and show Compact whenever a presentable task exists. Island phones hide the system status bar while the app is active. Those phones never show the status-bar fallback bar. `UIApplication.willResignActive` hides the in-app overlay immediately (no dismiss spring), unhides the status bar, and requests ActivityKit on the same callback so the home snapshot cannot keep the fake island and the system can absorb the scene into the hardware island. Returning to the foreground keeps the activity and restores Compact with `playAppear`. Expanded content sits below the hardware island. `.background` retries the request after `DownloadManager.suspend`. ActivityKit compact stays leading/trailing replicas of `569:38` because it cannot draw a free-floating 262pt capsule; Expanded and lock screen follow `570:259`. The widget can pause or resume the displayed task. Notch iPhones without a Dynamic Island hide the system status bar, shrink the capsule to the leading slot during flight, then show a solid-blue capsule (white icon, white progress border, no video info, no Expanded) in the key-window overlay. The system location/microphone/hotspot privacy indicator is not a third-party host; island and notch phones both request ActivityKit for lock-screen / banner Live Activities. A 2026-09-17 operator recording `tem/cmp.mp4` on iPhone 13 mini passed the shrinking flight, the landed blue capsule, lock-screen Live Activity, and pause-control sync. iPhone SE and iPad still show an in-app fallback bar after the capsule lands. macOS uses the same presentation rules only for title text on the flying capsule; progress remains in the downloads window.

### 6.6 Metadata

Metadata has two complementary paths:

- Catalog identification uses `FileNameParser`, `DirectorySemanticsParser`, `NFOMetadataParser`, `MediaIdentificationPipeline`, `EpisodeClusterPlanner`, and `MediaItemFactory`.
- Scanned file-library enrichment uses `LibraryMetadataEnricher` to query Wikidata (stripping trailing `(YYYY)`/`（YYYY）` suffixes, supporting direct `Q\d+` input, external-ID `haswbstatement` lookup for `P4983`/`P4947`/`P345`, `wbsearchentities` across `zh`/`en`/`ja`/`ko`, `wbgetentities` with `props=claims` to validate both `P31` film/TV types and `P580`/`P577` release years, conditional Wikipedia `pageprops.wikibase_item` discovery fallback with an 8s timeout, `wbgetentities` with `languagefallback=1` and `props=labels` for related entities, and `wbgetclaims?property=P18` for cast portraits) and Fanart.tv v3.2 (`/v3.2/movies/{id}`, `/v3.2/tv/{id}` supporting `source=wikidata` for posters, logos, 4K/HD backgrounds, and thumb fallbacks). The default Project API key is injected from git-ignored `Local.xcconfig` (`VANMO_FANART_PROJECT_API_KEY`) via `Config/Secrets.xcconfig` and `Info.plist` (`VanmoFanartCredentials`); an optional Personal API key is saved in device-local Keychain (`FanartCredentialStore`) from Settings. Clean non-matches (no Wikidata/Fanart error) are recorded in `MetadataCacheIndex.notFoundKeys` so detail pages skip automatic refetch until manual refresh or cache clear. Watch history on both platforms keeps media-server items and filters scanned file-library items to those with resolved metadata (`LibraryMetadataEnricher.hasResolvedMetadata`).
- Detail refresh uses `MetadataRefreshCoordinator` to load metadata, episodes, and cast from Emby, Jellyfin, Plex, or (for synced file-library items) Wikidata + Fanart.tv before persisting a `MetadataCacheRecord`.

`MetadataCache` is an actor that serializes index operations (`MetadataCacheIndex.currentSchemaVersion = 2`, keeping backward-compatible decoding for legacy `MetadataCacheRecord` and `CachedEpisodeInfo` JSON fields). Text fields, remote artwork URLs (`backdropRemoteURLs`, `logoRemoteURL`, `posterRemoteURL`), cast roles, and video/audio technical specifications (`videoCodec`, `videoBitDepth`, `bitRate`, `audioTracks`) are persisted before a bounded, deduplicated background artwork task downloads logo, backdrop, cast, and episode images. `MediaDetailProgressiveLoader` starts cache, server detail, seasons, and collections together and emits typed events in completion order. iOS and macOS stores merge those events into separate summary, cast, collection, episode, technical, and action states instead of publishing one aggregate detail snapshot. The UI renders basic `MediaItem` fields immediately; artwork completion is not on the text or list critical path. Emby/Jellyfin detail requests parse all `BackdropImageTags` indices, `Person.Role`, and episode `UserData`; Plex detail requests parse `meta.image`, `/library/metadata/{ratingKey}/arts`, `Role.role`, `Media`/`Stream` specs, and episode `viewOffset`/`viewCount`.

### 6.7 Subtitles

- `SubtitleParser` defines the parser abstraction; SRT and WebVTT implementations are available.
- `SubtitleManager` loads external subtitles, handles encoding, and finds the active cue.
- `OnlineSubtitleService` aggregates providers. OpenSubtitles, Shooter, and SubHD are registered at app startup.
- AVFoundation or `VPlayer` supplies subtitle data. `VPlayer` decodes embedded text/bitmap (PGS/VOBSUB) and external ASS/SSA/SRT/WebVTT tracks (with encoding auto-detection, explicit limit errors, and ±60s delay) as time-evaluated `SubtitleEvent` payloads (`SubtitlePresentation`) and `subtitleFonts` bytes; platform mappers (`VPlayerSubtitleMapper` / `MacVPlayerSubtitleMapper`) register embedded fonts and forward structured events onto the shared `VPlayerSubtitleOverlay` inside `SubtitleOverlayView` (iOS) and `MacSubtitleOverlayView` (macOS) on a unified aspect-fit canvas (supporting `\pos`, `\move`, `\fad`, `\t`, `\clip`, font/color/outline/shadow/kerning/scale/rotation, and bitmap placement/scaling, with adaptive 10Hz static / ~30Hz animation-window refresh).
- Mid-playback embedded subtitle track switches on the `VPlayer` path rebuild the active cue from `VPlayer`'s bounded per-stream packet history (at least 30 seconds and at most 2048 packets, cleared on open, stop, or segment change) without opening a second upstream connection; the SDK also merges open-ended and same-identity closed subtitle events so history replay and seek backfill cannot duplicate a cue. `VPlayerEngine` and `MacVPlayerEngine` force-publish the rebuilt cue after a successful embedded or external selection because `PlayerViewModel` and `MacPlayerViewModel` clear their displayed cue before switching; failed switches refresh the displayed cue unless a newer selection cancelled them. This keeps the current cue visible even when the new track currently shows identical content.
- iOS and macOS apply the persisted `SubtitleStyle` / `MacSubtitleStyle` live to AVFoundation/plain-text cues and standard dialogues (both external SRT/VTT and embedded FFmpeg-normalized or non-positioned ASS/SSA dialogue cues), while preserving author layout, geometry, animation, and colors for explicitly positioned or animated ASS/SSA cues (`\pos`, `\move`, `\fad`, `\t`, `\clip`, `\an`/`\a`, `\fr*`, `\fa*`, scaling/shear) and middle-aligned (`middle*`) ASS styles. Attributed content with real text outranks image content; attachment-only attributed strings fall through to the bitmap renderer. Bitmap subtitles retain their pixel colors, fit proportionally within the unified aspect-fit canvas, and then apply the user size scale. On iOS, the in-player format action is hidden when no embedded subtitle track exists.

### 6.8 CloudKit Synchronization

`CloudSyncCoordinator` is a `@MainActor ObservableObject`:

- It responds to app launch, foreground transitions, and write-path triggers.
- It debounces frequent writes by 500 milliseconds.
- Overlapping `performSync` calls coalesce into one in-flight run plus one pending follow-up.
- It uses `CloudSyncConflictResolver` to merge conflicts that SwiftData and CloudKit have delivered locally. File-based progress keeps the later `lastPlayedAt` (and the farther position when those timestamps are within two seconds). File-based favorites keep the later `favoriteUpdatedAt`. Watched stays true once set. Duplicate host-based `SavedConnection` rows with the same identity (`type + host + port + username`, with port `0` treated as the type default and SMB `guest` treated as empty) collapse to the earlier `addedAt` (then UUID) winner: local media, bookmarks, and `CloudMediaState` keys remap, then the extra CloudStore row is deleted so CloudKit does not keep two records. OAuth rows collapse on `type + accountKey` (provider user id; pCloud also includes the API host). Plex rows with `accountKey` collapse on `clientIdentifier + account name` and ignore the chosen endpoint URI; Plex rows that still lack `accountKey` keep the host identity. Local folders, and OAuth rows that still lack `accountKey`, are not merged. Duplicate `CloudMediaState` rows with the same `mediaKey` and duplicate live folder bookmarks with the same `connectionId + path` collapse to one winner. Emby / Jellyfin / Plex items do not take CloudKit progress or favorites; the media server stays authoritative.
- Connections and bookmarks use modification timestamps and device identifiers. Deleting a connection cancels an in-flight scan, drops in-memory `MediaItem` UI references, then writes a per-device `ConnectionTombstone` and clears that device's LocalStore `MediaItem` / `PlaybackRecord` rows. The CloudStore `SavedConnection` row stays so other devices keep the connection. The legacy global `deletedAt` field still hides a row everywhere if it is already set; new deletes do not write it.
- Playback progress and favorites synchronize through `CloudMediaState`, not the complete `MediaItem`. The CloudKit `mediaKey` is `connectionId + normalized server path`, not `fileURL.absoluteString`, so a catalog placeholder (`vanmo://playback/smb/...`) and a live `smb://` stream URL for the same file share one row. Live SMB URLs must not carry credentials into CloudKit.
- Home continue-watching rows whose `sourceConnectionId` is not a connection visible on this device are hidden.

The coordinator does not implement a transport protocol. The CloudKit-enabled SwiftData `ModelConfiguration` performs the underlying synchronization.

After launch or foreground merge, iOS and macOS reload CloudStore connections visible on this device and activate IDs that this device has not processed yet (`cloudSync.processedConnectionIDs`). Activation reuses the existing `connectAndScan` / Emby live refresh / bookmark-sync path. Local folders are not full-scanned. A newly imported connection that still lacks a Keychain item, OAuth token, or Plex server token is marked failed and does not auto-present the editor; selecting that connection does. An empty Keychain password is a confirmed no-password save and does not re-prompt. Saving a host-based connection (`type + host + port + username`) reuses the matching live or locally tombstoned CloudStore row instead of inserting a second one. Saving an OAuth or Plex login writes `SavedConnection.accountKey` and reuses the matching row; the new token is stored on the row collapse will keep. A Plex login also stamps that key onto an older row whose saved endpoint is any address still reported for the same server, so a shared-server token that cannot call plex.tv does not leave a second row behind. A CloudKit-imported duplicate of a visible identity is collapsed onto that winner and deleted from CloudStore; it is not scanned as a second connection. The loser's Keychain password, OAuth credential, and Plex token move to the winner when the winner has none. On launch and foreground, this device fills `accountKey` for OAuth and Plex rows whose local token can still answer a provider identity request. Local folders are not merged. Credentials stay out of CloudKit and do not use iCloud Keychain; the 2026-09-03 decision keeps on-device Keychain only. `accountKey` is a provider user id or Plex server id plus account name, not a secret.

### 6.9 Interface Language

`VanmoCore` owns the interface-language preference, process lock, string catalog, and duration/episode formatters. It still must not import SwiftUI, UIKit, or AppKit.

- `AppLanguagePreference` stores `chinese`, `english`, or `system` under `app.interfaceLanguage`. The default is Chinese.
- `AppLanguage.lockForCurrentProcess()` runs at iOS and macOS app launch. Changing the preference does not restyle the current process.
- `L10n.tr` reads Chinese source keys from `Localizable.xcstrings` and an embedded English table.
- Follow System maps system Chinese to `zh-Hans` and every other system language to `en`.
- Brand and protocol names stay in their original form. Server titles and system `localizedDescription` values are not translated.

Interface-language settings on both apps expose the three options and remind the user that the next launch applies the change. iOS appearance separately exposes Follow System, Day, and Night; retired light-only color themes migrate to Day.

## 7. Playback Architecture

### 7.1 Engine Selection

`SupportedFormat.detect(from:)` and `SupportedFormat.prefersVPlayer(for:)` select a playback path:

- Native HLS playlists (`.m3u8` / `.m3u`) use AVFoundation (`AVPlayerEngine` on iOS, `AVPlayer` on macOS).
- Non-HLS media (`mp4`/`mov`/`m4v`/`mkv`/etc.) and `smb://` / `ftp://` / `sftp://` use `VPlayer` (`VPlayerEngine` on iOS, `MacVPlayerEngine` on macOS) via the localhost `PrefetchProxy` for remote sources.
- Disc images and disc structures:
  - `.iso` disc images and remote BDMV directories explicitly report unsupported on both platforms (pure-Swift UDF reader deferred).
  - Local unencrypted BDMV directories and `.mpls` playlists are parsed by `BDMVPlaylistParser` into `.m2ts` segments and opened via `VPlayer.open(segments:)` on both iOS and macOS.

### 7.2 iOS

`PlayerEngine` unifies playback state, time, duration, buffering, subtitles, track selection, and controls:

- `AVPlayerEngine` wraps AVPlayer, native media selection, system buffering state, and text subtitles.
- `VPlayerEngine` wraps `VPlayer` (LGPL FFmpeg + MetalVideoOutput + SampleBufferVideoOutput + AVAudioEngineOutput). `VPlayerSurfaceUIView` mounts both `pictureInPictureLayer` (`AVSampleBufferDisplayLayer`, syncing `videoGravity` with `scaleMode`) and `videoLayer` (`CAMetalLayer`, updating `drawableSize` and `contentsScale` on layout) so Picture in Picture and Apple system Dolby Vision dynamic RPU passthrough (`.systemPassthrough`) operate on a unified surface. Home inline preview initializes `VPlayer` with `PictureInPictureConfiguration(isEnabled: false, startsAutomaticallyFromInline: false, prohibitsBackgroundAudio: true)` and lazily calls `player.enablePictureInPicture(...)` only when promoted to full-screen (`isPictureInPictureAllowed == true` and `AVPictureInPictureController.isPictureInPictureSupported()`).
- Hardware decoding (`DecodePolicy.hardwareFirst` with automatic per-stream software fallback) and channel policy (`ChannelPolicy`: auto/stereo/surround) are configured per instance from `PlaybackPreferences` and `AudioOutputMode`.
- Network, authentication, cancellation, and container-open failures remain typed errors rather than retrying the whole session in software mode.

`PlayerViewModel` subscribes to engine Combine publishers and manages:

- Catalog URL resolution and prefetch registration. A prefetch session keeps concurrent range readers. After the playhead is reported, it first fills about 15 seconds or 8 MiB before the playhead so a resume keyframe is local, and repeats that only after a seek that leaves the forward window, then fills forward until 180 seconds or 256 MiB, and drops fully written chunks farthest from the playhead. The progress-bar gray span is that contiguous cached range mapped across the file (with `VPlayer.bufferingChanged` forward seconds as fallback when no proxy is used). AVFoundation still publishes `loadedTimeRanges` when there is no prefetch session. Local files show the full duration as already local. Progressive Emby, Jellyfin, and Plex file URLs register the same localhost prefetch proxy as SMB, FTP, and SFTP. Their HLS transcode playlists stay direct. Baidu official links still bypass the proxy.
- Resume position, progress persistence, completion state, and CloudKit change markers.
- Emby/Jellyfin playback reporting. While a transcode playlist plays, start, progress, and stop reports carry that playlist's server-assigned `PlaySessionId` with `PlayMethod=Transcode`, so progress keeps the server's transcode job alive and stop ends it. Transcodes that a quality change replaced, superseded, or failed to open are ended with `DELETE Videos/ActiveEncodings` on the next adopted URL or on stop.
- External and online subtitles with preference restoration. On `VPlayerEngine`, both embedded and external (ASS/SSA/SRT/VTT) subtitles and delay adjustments are driven by `VPlayer`.
- Remote external-subtitle listing and download starts after playback and is generation-guarded, so it cannot delay first play or write stale tracks after an episode switch.
- Episode lists and episode switching.
- Live-stream retries, gesture state, playback rate, chapters, video quality, and local intro-skip marks.
- Progress-bar drags and horizontal swipes seek the playing engine. The on-screen picture is the preview; iOS does not open a second demuxer or thumbnail card. The progress fraction and current-time label follow the finger while seeks coalesce. Release seeks once, reports progress once, and resumes only when the gesture began during playback or buffering.
- Quality options (`360p`–`1080p` plus original) persist in `PlaybackPreferences`. Emby and Jellyfin lower choices call PlaybackInfo and open the returned transcoding playlist with AVPlayer. Plex lower choices open a transcoded `start.m3u8`. Original stays the direct file URL and plays through the localhost prefetch proxy. If the transcode URL fails to open, playback falls back to that direct URL. A multi-variant HLS item already on AVPlayer changes `preferredMaximumResolution` and `preferredPeakBitRate` in place. Local files and SMB/FTP/SFTP keep the original bitstream. Media-server HLS playlists bypass prefetch.
- Skip Intro appears when the current time is inside a chapter-title, Emby/Jellyfin/Plex marker, or locally stored intro window.
- The AirPlay route picker is always visible. Video AirPlay is enabled only on AVFoundation HTTP(S) MP4/HLS paths. VPlayer paths show an unsupported-video-AirPlay notice.

### 7.3 macOS

macOS does not reuse the iOS `PlayerEngine` implementation:

- The native path is an AVPlayer owned directly by `MacPlayerViewModel`.
- The FFmpeg path is adapted by `MacVPlayerEngine` and rendered via `MacVPlayerView` (`MacVPlayerSurfaceNSView` mounting `pictureInPictureLayer` + `videoLayer` with `drawableSize` / `backingScaleFactor` sync).
- `MacPlayerEngineFactory` returns an engine kind (`avFoundation`, `vplayer`, or `unsupportedDisc`) that the ViewModel uses to select the implementation.

This supports AppKit window and keyboard-command integration, but creates two playback orchestration paths that must remain behaviorally aligned.

macOS follows the same post-play, generation-guarded remote-subtitle discovery and source-error policy as iOS, and shares `VPlayer`'s full embedded/external subtitle (ASS/SRT/VTT + PGS/VOBSUB) and delay support via `MacVPlayerSubtitleMapper`, `MacSubtitleOverlayView`, and the shared `VPlayerSubtitleOverlay` (including `MacSubtitleOutlineWeight`, unified aspect-fit text/bitmap rendering, `\pos`/`\move`/`\fad`/`\t`/`\clip` effects, 30Hz animation-window refresh, and viewport-proportional bitmap scaling). `MacVPlayerEngine` uses `VPlayer` async lifecycle and `MacScrubPreviewLane` (`VPlayer.ScrubPreviewSession`) for full-format scrub preview frames. `MacPlayerViewModel` delegates 10Hz timeline ticks (`currentTime`, `duration`, `cacheStart`, `cacheEnd`, `scrubPreviewTime`, `scrubPreviewImage`) into `MacPlayerTimelineState` so only progress-bar, timestamp, skip-intro, and chapters subviews re-render per tick. It also orchestrates Emby/Jellyfin/Plex quality switching (`PlaybackPreferences.videoQuality`, `EmbyTranscodeClient`, `HlsTranscodePrimer`, `MacHlsSegmentFixServer`, hold-frame transition cover, `PlaySessionId` propagation, `DELETE Videos/ActiveEncodings` cleanup, and direct-stream fallback), Skip Intro resolution (`EmbyIntroMarkerFetcher` / `PlexIntroMarkerFetcher`, embedded chapter match, and local `IntroSkipStore`), and macOS Now Playing / hardware media keys (`MacNowPlayingController` backed by `MPNowPlayingInfoCenter` and `MPRemoteCommandCenter`, cleaned up on window close). The persistent AVPlayer time-control observer remains installed across item loads; per-item and VPlayer subscriptions are still replaced during engine cleanup. The player window reapplies its aspect-fit frame after the autosaved frame is restored, so opening does not resize a second time. `MacPlayerControlsOverlay` renders a cinema-dark HUD (top title/spec pill + `Episodes` / `Quality` / `Audio / Subtitles` drawer toggles, floating `Skip Intro` pill, bottom `980×92` glass control deck with Prev/Next Episode buttons, `15s` skip, chapters/intro popover, `AVRoutePickerView` AirPlay route picker, PiP toggle, 60fps `ScreenEdgeLoadingLight` / `MacPlayerLoadingArc`, and right-side `300px` multi-tab floating drawer `MacPlayerTrackDrawer`). Scrubbing shows a `164×92` preview card with leaning cat artwork and, when a prefetch URL exists, reads frames from that same URL. Loading and buffering use a center indicator that is separate from the play button. The gray track span uses the same cache mapping as iOS.

## 8. Key Data Flows

### 8.1 Connection, Scan, and Import

```mermaid
sequenceDiagram
    participant UI as Connections UI
    participant VM as ConnectionsViewModel
    participant KC as Keychain/OAuth
    participant RF as RemoteFileService
    participant SC as ScanCoordinator
    participant MS as MediaScanner
    participant DB as SwiftData
    participant PQ as MediaProbeQueue

    UI->>VM: Connect or synchronize a directory
    VM->>KC: Load credentials
    VM->>RF: Connect and list or stream media
    alt Media-server delta synchronization
        RF-->>VM: AsyncThrowingStream of ServerMediaItem pages
        VM->>MS: importServerMediaItems
    else File-based connection
        VM->>SC: start with scope and options
        SC->>MS: scanRemoteDirectory
        MS->>RF: Concurrent listDirectory calls
    end
    MS->>DB: Incremental insert, update, and prune
    MS-->>SC: ScanResult and probe candidates
    SC->>PQ: Enqueue probe candidates
    PQ->>DB: Save technical metadata
    VM-->>UI: Publish completion and refresh the library
```

The Emby/Jellyfin home screen also has a live path. A Library ViewModel directly loads resume items, favorites, virtual folders, and previews, then merges relevant items into SwiftData. This is separate from a full catalog scan.

### 8.2 Playback

```mermaid
sequenceDiagram
    participant UI as Media Detail / Browser
    participant AS as AppState
    participant PVM as PlayerViewModel
    participant DB as SwiftData
    participant RF as RemoteFileService
    participant PF as PrefetchProxy
    participant EN as AVPlayer / VPlayer
    participant SV as Media Server

    UI->>AS: play MediaItem
    AS->>PVM: Create player
    PVM->>DB: Load connection and resume position
    PVM->>RF: Resolve catalog URL
    PVM->>PF: Register remote HTTP(S) session
    PF-->>PVM: Return localhost URL
    PVM->>EN: Load, seek, and play
    EN-->>PVM: Publish state, time, buffering, and subtitles
    PVM->>SV: Report started, progress, and stopped when supported
    PVM->>DB: Save progress and track preferences
```

### 8.3 Metadata Detail

1. The detail screen immediately renders base fields from `MediaItem`. On iOS, `MediaDetailView` presents a continuous parallax `486pt` hero header (backdrop-first with automatic 5-second cross-fade carousel for multi-backdrop items and poster fallback) above the action row, synopsis, episodes, cast, collections, and `MEDIA SPECIFICATIONS`.
2. `MediaDetailProgressiveLoader` concurrently reads `MetadataCache` and starts supported detail, season, and collection requests.
3. Each completed request emits a typed update; the selected season starts its first episode page without waiting for unrelated requests.
4. Detail text and remote artwork URLs are persisted first. Bounded background image caching cannot delay summary, cast names, seasons, episodes, or collections.
5. Platform stores apply updates to component-scoped observable state, so a cast, collection, episode, or artwork update does not invalidate the root detail view. On iOS, episode progress and watched badges merge server state with local SwiftData episode rows when loading and upon dismissing the player or toggling watched state.
6. Generation and cancellation checks prevent stale requests from overwriting the current detail.

### 8.4 iOS Visual Verification

iOS UI evidence is visual. The repository has no UI-test target and no automated UI driver.

1. Physical-device journeys use `./run_device.sh` to install and launch Vanmo. The operator captures screenshots and a screen recording of the exact walk, plus sanitized Console lines when behavior is stateful.
2. Simulator journeys are agent-operated. The agent launches Vanmo with `./run_device.sh --simulator`, interacts with the Simulator, and captures screenshots or recordings through `simctl io`.
3. A screenshot or recording proves only the frames that were captured. It does not replace Figma comparison, accessibility review, or a real-source product journey.
4. Device-only behavior still requires a connected, trusted, signed device. Simulator frames do not prove physical-device hardware, signing, background execution, or Dynamic Island behavior.

## 9. State, Concurrency, and Events

### 9.1 State Ownership

- App navigation and player presentation: `AppState` / `MacAppState`.
- Screen state and use-case orchestration: platform ViewModels and Stores.
- Persistent entities: SwiftData `@Model` types.
- Shared long-lived services: singletons such as `DownloadManager` and `CloudSyncCoordinator`.
- Concurrent file and network state: actors such as `MediaScanner`, `PrefetchProxy`, `MetadataCache`, and `SubtitleManager`.

### 9.2 Concurrency Rules

- UI ViewModels are generally isolated to `@MainActor`.
- Network DTOs use `Sendable`; SwiftData `@Model` objects should not be returned directly from task groups.
- `ModelContext` access generally returns to the main actor.
- Directory scanning, remote search, home previews, and detail aggregation use task groups or `async let` with concurrency limits.
- Long-running work uses cancellation, generation identifiers, or idempotent cleanup to reject stale results and release resources.

### 9.3 Cross-Screen Events

The project uses three event mechanisms:

- SwiftUI environment objects for directly shared state.
- `@Published` nonces and counters for events that must survive view unmounting.
- `NotificationCenter` for favorite changes and macOS playback commands.

New cross-module events should first have an explicit state owner. Global notifications are best reserved for platform commands or lifecycle boundaries.

## 10. Tests and Verification

The repository has `VanmoCore` package tests. iOS UI is verified visually: physical-device screenshots and recordings, plus agent-operated Simulator walks. There is no UI-test target.

```bash
swift test --package-path Packages/VanmoCore
```

The tests cover:

- File-name, directory-semantics, and NFO parsing.
- `MediaItemFactory` and incremental scanning.
- Download task persistence and directory resolution.
- Catalog playback URLs.
- Remote-service capability declarations.
- Schema and foundational enum mappings.

As of September 17, 2026, all three `./init.sh` baseline stages complete with no failures: the `VanmoCore` suite, the CloudKit/multiplatform static check (including XcodeGen drift, target source whitelist, and VanmoCore UI-import guards), and the Advanced Harness documentation and live narrative-consistency check. The documentation stage checks required files, repository-local links, init stage count, plan-index Status, spec/plan Status, and QUALITY current-baseline command paths.

Focused iOS Simulator Debug compile remains a separate evidence command. iOS physical-device UI evidence is a screenshot and screen-recording walk. Simulator UI evidence is an agent-operated `./run_device.sh --simulator` walk with `simctl` captures.

Other verification entry points:

```bash
# Resolve dependencies and run the shared, boundary, and documentation baseline
# The documentation stage requires Python 3.
./init.sh

# After the fast baseline, add Debug compile evidence for both apps
./init.sh --full

# Check CloudKit and multiplatform boundaries without building
./scripts/check-cloud-sync-multiplatform-scope.sh

# Check XcodeGen drift, target source whitelist, and VanmoCore UI imports
./scripts/check-architecture-guards.sh

# Compile one application target without launching it.
# Run the two platforms serially; they share SourcePackages and stay off Xcode's cache.
./scripts/check-app-build.sh ios-simulator
./scripts/check-app-build.sh macos

# Build and run on an iOS device, simulator, or macOS (shares Xcode's default DerivedData)
./run_device.sh
./run_device.sh --simulator
./run_device.sh --macos

# Build the iOS Release IPA
./build_ipa.sh
```

See `docs/RELIABILITY.md` for the complete command stages and evidence boundaries.

## 11. Known Constraints and Risks

1. **Substantial platform-layer duplication.** iOS and macOS maintain separate connection, library, search, and player ViewModels. `VanmoCore` shares infrastructure, but use-case orchestration remains platform-specific.
2. **Large ViewModels and views.** The iOS `PlayerViewModel`, `ConnectionsViewModel`, `LibraryViewModel`, and their macOS counterparts combine state, network orchestration, mapping, and persistence. Changes require focused data-flow verification.
3. **Placeholder protocol support.** UI-visible connection types are not all production-ready. NFS, DLNA, and several official cloud-drive integrations require further implementation. FTP is implemented; 2026-08-31 iOS Simulator and VanmoMac runs recorded login, listing, KSPlayer prefetch play, and Files-browser download. SFTP is implemented as a password-authenticated Citadel client; 2026-08-31 iOS Simulator and VanmoMac runs recorded login, listing, KSPlayer prefetch play (`source=sftp`), and Files-browser download.
4. **SwiftData migration is version 1 only.** `VanmoSchemaV1` and an empty `VanmoSchemaMigrationPlan` describe the current models. The next non-additive change needs a later version and a lightweight stage. Launch can still delete an unreadable LocalStore or CloudStore once; a second local failure can still `fatalError`.
5. **CloudKit attach can still assert.** Launch uses `.private("iCloud.com.vanmo.app")` when sync is enabled. A thrown create falls back to `.none`, but an unbound-container `CKContainer` assert is not catchable. Real sync evidence still requires a signed device or Mac, an iCloud account, and the bound container. Simulator Debug is not CloudKit evidence.
6. **iOS UI evidence is visual, not automated.** Physical-device walks require screenshots and a screen recording. Simulator walks are agent-operated. Broader iOS/macOS player or real-source journeys still depend on later recorded visual evidence.
7. **Playback implementations can drift.** iOS and macOS do not share one AVFoundation/KSPlayer adapter protocol.
8. **Documentation routing can drift.** All Harness state belongs under `docs/` and must remain consistent with current code, `project.yml`, package manifests, and this architecture document.

## 12. Extension Guidelines

Place new work according to these rules:

- Cross-platform models, protocols, remote services, scanning, downloads, subtitle logic, and metadata logic belong in `Packages/VanmoCore/Sources/VanmoCore/`.
- New iOS screens and platform behavior belong in `Vanmo/Features/` or `Vanmo/Core/`.
- New macOS screens, windows, and platform behavior belong in `VanmoMac/UI/` or `VanmoMac/Player/`.
- Share a visual component between targets only when it has no UIKit/AppKit dependency and both applications need it.
- Add targets, packages, resources, compilation conditions, and entitlements through `project.yml`, then regenerate the Xcode project.
- Every new SwiftData model must be assigned to either `LocalStore` or `CloudStore`, followed by updates to `ModelContainerFactory` and relevant tests.
- Every new remote protocol must implement `RemoteFileService` and define its factory mapping, capabilities, credential strategy, playback URL persistence strategy, and tests.
- Prefer actors for long-lived concurrent state. Keep UI-observable coordinators isolated to `@MainActor`.

## 13. Recommended Reading Order

1. `AGENTS.md` for operating constraints and task routing
2. `ARCHITECTURE.md`, `docs/QUALITY_SCORE.md`, and `docs/PLANS.md`
3. The governing entry in `docs/exec-plans/active/` and related file in `docs/product-specs/`
4. `project.yml` and `Packages/VanmoCore/Package.swift`
5. `Vanmo/App/VanmoApp.swift` and `Vanmo/App/ContentView.swift`
6. `VanmoMac/App/VanmoMacApp.swift` and `VanmoMac/App/VanmoMacRootView.swift`
7. `Packages/VanmoCore/Sources/VanmoCore/Storage/ModelContainerFactory.swift`
8. `Packages/VanmoCore/Sources/VanmoCore/Models/MediaItem.swift`
9. `Packages/VanmoCore/Sources/VanmoCore/Protocols/RemoteFileService.swift`
10. `Packages/VanmoCore/Sources/VanmoCore/Network/ServiceFactory.swift`
11. `Packages/VanmoCore/Sources/VanmoCore/Storage/MediaScanner.swift`
12. The iOS and macOS Connections and Library ViewModels
13. The iOS and macOS Player ViewModels and engine implementations
14. The Metadata, Download, Subtitle, Prefetch, and CloudSync subsystems

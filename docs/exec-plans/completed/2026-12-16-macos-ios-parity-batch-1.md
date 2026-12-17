# macOS–iOS Parity Batch 1: Playback Surface, Progress Sync, Search Pool, OpenSubtitles UI, and Privacy Manifest

**Status:** Completed  
**Status detail:** All 5 Batch 1 tasks implemented, multi-round post-task code reviews resolved, static checks and macOS Debug build passed, and live macOS operator acceptance completed on 2026-12-17  
**Created:** 2026-12-16  
**Completed:** 2026-12-17  
**Plan type:** Cross-platform parity implementation (bug fixes + foundational infrastructure)  
**Related reliability authority:** [`../../RELIABILITY.md`](../../RELIABILITY.md)  
**Related security authority:** [`../../SECURITY.md`](../../SECURITY.md)

## Objective

Synchronize five P0/foundational iOS improvements and confirmed macOS gaps into `Vanmo-macOS` so desktop playback rendering, playback-progress persistence across Home/Detail, remote search responsiveness, OpenSubtitles credential configuration, and App Store privacy declarations match the current iOS baseline.

## Scope

1. **Task 1 — VPlayer Dolby Vision passthrough & PiP surface isolation (`VanmoMac/Player/`):**
   - `MacVPlayerEngine.swift`: Publish `pictureInPictureActivePublisher`, `pictureInPicturePossiblePublisher`, and `surfaceSyncPublisher`; subscribe to `VPlayer.pictureInPicture?.events` (`.willStart`, `.didStart`, `.didStop`, `.failed`) and KVO `isPictureInPicturePossible`; bump `surfaceSyncSubject` on `.ready`, `.firstFrame`, and `.dolbyVision`; expose `togglePictureInPicture()` / `stopPictureInPicture()`; actively stop any active PiP session in `stop()` and cancel `pipTask` on teardown/recreation.
   - `MacAVPlayerView.swift`: Render AVFoundation playback through an `AVPlayerLayer`-backed `NSView` (`MacAVPlayerLayerNSView`) with `MacAVPictureInPictureController` so HLS/AVPlayer streams support PiP alongside VPlayer.
   - `MacPlayerViewModel.swift`: Publish `vplayerSurfaceSyncRevision`, `isPictureInPictureActive`, and `isPictureInPicturePossible`; expose `isPictureInPictureSupported`, `canTogglePictureInPicture`, `togglePictureInPicture()`, and `stopPictureInPicture()` across both VPlayer and AVPlayer; reset PiP state on engine stop; expose `VideoScaleMode.avPlayerViewVideoGravity` internally for `MacVPlayerSurfaceNSView`.
   - `MacVPlayerView.swift`: Pass `surfaceSyncRevision` and `isPictureInPictureActive` to `MacVPlayerSurfaceNSView`; verify `superlayer === rootLayer` ownership; sync `pictureInPictureLayer.videoGravity = attachedScaleMode.avPlayerViewVideoGravity`; set `videoLayer.isHidden = isPictureInPictureActive || player.isSystemDolbyVisionActive`.
   - `MacPlayerView.swift`, `MacPlayerControlsOverlay.swift`, `MacPlayerCommands.swift`, `VanmoMacApp.swift`: Wire `surfaceSyncRevision` and `isPictureInPictureActive` into `MacVPlayerView`, add a bottom-deck PiP toggle button + `P` shortcut / Playback menu command, and render a full-frame cinema-dark PiP active placeholder with exit action when `viewModel.isPictureInPictureActive` is true.
2. **Task 2 — MediaDetail & Home playback progress sync + `EpisodeInfo` field preservation (`VanmoMac/UI/MediaDetail/`, `VanmoMac/UI/Library/`):**
   - `MacMediaDetailStore.swift`:
     - Fix `nextEpisodeToPlay` to prefer the first unwatched in-progress episode (`!isWatched && lastPlaybackPosition > 0`), then the first unwatched episode, then the first episode.
     - Preserve all `EpisodeInfo` technical and playback-state fields (`videoWidth`, `videoHeight`, `videoCodec`, `videoBitDepth`, `bitRate`, `dynamicRange`, `audioTracks`, `lastPlaybackPosition`, `isWatched`) in `mergeEpisodeBackdrops`.
     - Add `fetchLocalEpisodes(for:in:)`, `mergeLocalProgress(into:localItems:)`, `syncLocalPlaybackStates(for:in:)`, `syncServerPlaybackStateIfNeeded(for:in:)` (matching iOS 60-second local-recency guard and generation/key checks), and `applySeriesWatchedState(_:for:in:)`.
     - Sync stored SwiftData rows in `toggleWatched(for:modelContext:)` and propagate `seriesPosterURL`, `lastPlaybackPosition`, and `isWatched` in `makeEpisodeItem(from:show:)`.
   - `MacMediaDetailView.swift`: Run `syncServerPlaybackStateIfNeeded` concurrently with `store.load`, call `syncLocalPlaybackStates` after load and on `appState.watchHistoryChangeNonce` changes, and pass the episode resume position when launching playback from detail.
   - `MacLibraryViewModel.swift`: Update `reloadWatchHistory()` to sync detached `folderPreviews` and `scannedFolderPreviews` via `PlaybackProgressPersistence.syncState(for:in:)` and persist updated home cache; add `syncFolderPreviewProgress(from:connectionId:)` for non-preview Emby refreshes.
3. **Task 3 — Search connection pool & incremental result publishing (`VanmoMac/UI/Search/`):**
   - `MacSearchViewModel.swift`: Add `MacSearchServicePool` actor caching connected services per `Equatable` `SearchConnectionSnapshot` (invalidate on connection removal, prune on connection list change, single retry only on reused sessions); publish local library hits immediately, await `previousTask?.value` before touching pooled non-thread-safe services, and merge each remote source incrementally via callback as it completes.
   - `MacSearchResultsView.swift`: Keep displaying `resultsList` while `isSearching` is still true once `sections` is non-empty, adding a compact inline progress indicator in the header summary pill instead of replacing incremental results with a full-screen spinner.
4. **Task 4 — macOS Preferences OpenSubtitles configuration UI (`VanmoMac/UI/Settings/`):**
   - `MacSettingsViewModel.swift`: Load and manage `openSubtitlesAPIKey`, `openSubtitlesUsername`, `openSubtitlesPassword`, `openSubtitlesStatusMessage`, and `isTestingOpenSubtitles` backed by `OpenSubtitlesCredentialStore` / `OpenSubtitlesProvider.testLogin()`, and clear credentials in `resetAllSettings()`.
   - `MacSettingsWindowView.swift`: Add an OpenSubtitles glass settings card inside `subtitlesPane` (toggle, API Key / username / secure password fields, Save, Test Sign-In with loading state, Clear destructive action, status message, and Keychain notice) styled with `MacDesignTokens`, `MacThemeColors`, and `MacCatAmberToggleStyle`, supporting Night/Day themes, Reduce Motion, and accessibility labels.
5. **Task 5 — `Vanmo-macOS` Privacy Manifest Disk Space declaration (`VanmoMac/Resources/`, `docs/`):**
   - `VanmoMac/Resources/PrivacyInfo.xcprivacy`: Declare `NSPrivacyAccessedAPICategoryDiskSpace` with reason `85F4.1` for `MacDownloadManagementView.storageStats`.
   - `docs/SECURITY.md`: Document the macOS-only `85F4.1` Disk Space declaration while keeping iOS and `VanmoCore` accurate.
   - `docs/exec-plans/tech-debt-tracker.md`: Remove the resolved `macOS Downloads PrivacyInfo` row.

## Out of Scope

- Batch 2 items (macOS playback quality switching, Emby transcode `PlaySessionId`, Skip Intro, macOS Now Playing / media keys, subtitle outline weight & PGS scaling, chapters/AirPlay/prev-next HUD buttons, `PlayerTimelineState`, 60fps perimeter glow).
- Batch 3 items (macOS MediaDetail `MEDIA SPECIFICATIONS` / multi-backdrop carousel / episode progress badges, search history persistence, Favorites 4K/Unwatched filters, Home Hero inline preview).
- Changes to `Vanmo/` (iOS target), `project.yml`, or `VanmoCore` public APIs (unless a narrow supporting fix is needed).

## Verification Steps and Required Evidence

1. `./scripts/check-harness-docs.sh` — 0 failures.
2. `./scripts/check-cloud-sync-multiplatform-scope.sh` (includes `./scripts/check-architecture-guards.sh`) — 0 failures.
3. `swift test --package-path Packages/VanmoCore` — confirm no new regressions (note pre-existing `BoxOAuthTests.testConcurrentRefreshIsCoalescedIntoOneOperation` if unsigned environment reproduces it).
4. `./scripts/check-app-build.sh macos` — isolated macOS Debug compile evidence passes with 0 errors.
5. `post-task-code-reviewer` subagent review of the final diff, addressing justified findings and re-verifying.

## Risks and Blockers

- **Pooled search sessions:** `SMBService` and similar services are not thread-safe across overlapping queries; `MacSearchViewModel` must await the cancelled previous task before issuing new remote searches and disconnect evicted entries cleanly.
- **Detached `MediaItem` mutation on macOS Detail:** `MacMediaDetailView` can receive temporary preview `MediaItem` instances from `MacLibraryHomeView`; `toggleWatched` and `syncServerPlaybackStateIfNeeded` must update both the in-memory item and the matching SwiftData row (`PlaybackProgressPersistence.findStoredItem`) without inserting stale rows.
- **Manual runtime acceptance:** Automated builds verify compilation and static boundaries, not live Dolby Vision passthrough, live Emby server resume sync, or real OpenSubtitles login; live desktop runtime verification remains an operator walk.

## Progress Log

- **2026-12-16:** Audited iOS vs. macOS parity across recent commits and current source; ran `ui-ux-pro-max` design-system and SwiftUI stack checks; verified green baseline (`check-harness-docs.sh` and `check-cloud-sync-multiplatform-scope.sh` both 0 failures); created Batch 1 execution plan.
- **2026-12-16 (Implementation):** Implemented all 5 Batch 1 tasks across `VanmoMac/` and Harness docs:
  1. `MacVPlayerEngine`, `MacVPlayerView`, `MacPlayerViewModel`, `MacPlayerView`: added `surfaceSyncPublisher` / `pictureInPictureActivePublisher`, `VPlayer.pictureInPicture` event binding, `videoLayer.isHidden = isPictureInPictureActive || player.isSystemDolbyVisionActive`, `pictureInPictureLayer.videoGravity` sync, PiP teardown on stop/recreate, and full-frame PiP placeholder with exit button.
  2. `MacMediaDetailStore`, `MacMediaDetailView`, `MacLibraryViewModel`: fixed `nextEpisodeToPlay` and `mergeEpisodeBackdrops` field preservation, added `syncLocalPlaybackStates`, `syncServerPlaybackStateIfNeeded`, `applySeriesWatchedState`, `watchHistoryChangeNonce` reload, episode resume position launch, and batch local-store sync for Home folder previews.
  3. `MacSearchViewModel`, `MacSearchResultsView`: added per-connection serialized `MacSearchServicePool`, immediate local-result publishing with incremental remote merges, and non-blocking inline search indicator while `sections` is non-empty.
  4. `MacSettingsViewModel`, `MacSettingsWindowView`: added Keychain-backed OpenSubtitles credential management and Preferences `Subtitles` glass card (Night/Day themes, Reduce Motion, accessibility labels, confirmation alert on clear).
  5. `VanmoMac/Resources/PrivacyInfo.xcprivacy`, `docs/SECURITY.md`, `docs/exec-plans/tech-debt-tracker.md`: added macOS `NSPrivacyAccessedAPICategoryDiskSpace` (`85F4.1`), updated Security docs, resolved the macOS debt row, and recorded the newly observed iOS `DownloadManagementView` Disk Space manifest gap in the tech-debt tracker.
- **2026-12-16 (Post-task review & verification):** Ran `post-task-code-reviewer` subagent and resolved all 10 findings (2 Critical, 4 Important, 4 Minor): eliminated `loadGeneration`/`loadedKey` race by coordinating `syncServerPlaybackStateIfNeeded` inside `MacMediaDetailStore.load` after initial `syncLocalPlaybackStates` and persisting managed-item updates; upgraded `MacSearchServicePool` to per-connection exclusive leases with cancellation-safe waiters and deferred disconnect so a slow source cannot block fast sources; replaced `reloadWatchHistory` N+1 queries with per-connection batch indexing and guarded `persistHomeCache()`; fixed PiP `pipTask` teardown, `.sink` cancellation in `MacPlayerViewModel`, and full-frame `Color.black` PiP placeholder layering; moved OpenSubtitles status message outside the toggle fold with clean `resetAllSettings()` and empty-form login test guard; fixed `docs/SECURITY.md` iOS Disk Space note.
- **2026-12-16 (PiP entry follow-up & review):** Added macOS player PiP entry points so PiP can be directly verified on desktop: bottom-deck HUD PiP toggle button (`MacPlayerControlsOverlay`), player shortcut `P` (`MacPlayerView`, modifier-free + focus restore on PiP transitions), dynamic Playback menu command `⇧⌘P` (`VanmoMacApp` + `MacAppState`), `AVPlayerLayer` + `MacAVPictureInPictureController` (`MacAVPlayerView`) for AVPlayer/HLS streams, and `MacVPlayerEngine.togglePictureInPicture()` + `pictureInPicturePossiblePublisher`. Ran a second `post-task-code-reviewer` pass and resolved all 9 findings (preserving `VPlayer.pictureInPicture.events` single-consumer `AsyncStream` across `stop()` and start-from-0 reuse; adding `avPlayerSurfaceRevision` + `dismantleNSView` + explicit `tearDown()` on VPlayer loads to prevent AVPlayer PiP detach/stale state across engine switches; scheduling async `refreshState()` off SwiftUI view updates; eliminating AVPlayer `willStop` flicker; broadening `stopPictureInPicture()` for `.willStart` transitions; restoring keyboard focus and syncing menu title).
- **2026-12-16 (PiP window scaling & resize snap-back fix + review):** Diagnosed via operator recording and live macOS 26 AVKit probes why VPlayer (`AVSampleBufferDisplayLayer`) PiP initially cropped frames and later snapped back/flickered on manual resize: (1) AVKit inserts `AVPictureInPictureSampleBufferDisplayLayerView` into `PIPPanel` with `translatesAutoresizingMaskIntoConstraints = false`, `autoresizingMask = []`, and no Auto Layout constraints; (2) mutating `player.pictureInPictureLayer.frame` while PiP is active triggers AVKit's bounds observer to snap `PIPPanel` back to default size (`339×190`). Switched to freezing `pictureInPictureLayer.frame` / `videoGravity` while PiP is active (`MacVPlayerView`) and instead applying `anchorPoint`/`position`/`CATransform3DMakeScale` directly to `AVSampleBufferDisplayLayerContentLayer` inside `CALayerHost` (`MacVPlayerEngine`), restoring identity transform, saved `anchorPoint`/`masksToBounds`, and `frame` on exit. Completed post-task review and addressed all 3 Important + 2 Minor findings (saving/restoring `masksToBounds` for `.fill` mode and `anchorPoint` + unconditional frame/`setNeedsLayout()` on exit for DV passthrough, calling `rootLayer.layoutIfNeeded()` before reading `hostBounds`, 2D affine bounding-box/norm math for rotated/portrait video, and re-syncing on `.firstFrame` while PiP is active).
- **2026-12-16 (PiP white border / exit flash & startup loading flicker fix + review):** Diagnosed from operator screen recording (`17.27.24.mov`) and live macOS 26 probe: (1) in Light/Day appearance, `PIPPanel`'s `NSNextStepFrame.layer.backgroundColor` is explicitly set to pure white `(1,1,1,1)` while `contentView`/`displayLayerView`/`CALayerHost` have `nil` background and `AVPictureInPictureCALayerHostView` starts at `y=350`, leaking a white border and exposing a large white region on PiP exit; (2) `.willStop` previously froze `contentLayer.transform` at small PiP scale during the expand-back animation; (3) startup loading flickered repeatedly due to initial `AVPlayer.timeControlStatus` `.paused`, premature VPlayer `.ready` during `performLoad()` / queued after `play()`, and un-debounced post-first-frame `.playing` ↔ `.buffering` / stall transitions. Fixed by forcing `.darkAqua` + pure black `backgroundColor` across `PIPPanel`, `NSNextStepFrame`, `contentView`, `displayLayerView`, and `CALayerHost` (in both `MacVPlayerEngine` and `MacAVPictureInPictureController`), keeping `pipPanelResizeObserver` active through `.willStop` → `.didStop`, suppressing premature load-phase state transitions (`isPerformingLoad`, `preserveLoadingStateUntilPlay`, ignoring stale `.ready`/`.preparing` when `.playing`, guarding `MacPlayerViewModel.setupPlaybackObservers()` with `!usesVPlayer && hasPreparedPlayback` and early `.loading`), and adding startup advancement continuity + two-sided hysteresis (`350ms` ON / `250ms` OFF with `pendingLoadingChromeTarget`) in `MacPlayerView`. Completed post-task review and resolved all 4 Important + 3 Minor findings.
- **Verification evidence (final):**
  - `plutil -lint VanmoMac/Resources/PrivacyInfo.xcprivacy` — OK.
  - `./scripts/check-harness-docs.sh` — 0 failures.
  - `./scripts/check-cloud-sync-multiplatform-scope.sh` (includes `./scripts/check-architecture-guards.sh`) — 0 failures.
  - `swift test --package-path Packages/VanmoCore` — 400 executed: 398 passed, 1 skipped (Keychain in unsigned test process), 1 pre-existing `BoxOAuthTests.testConcurrentRefreshIsCoalescedIntoOneOperation` baseline failure (no `VanmoCore` files modified).
  - `./scripts/check-app-build.sh macos` — PASS (`xcodebuild_exit=0`, evidence `build/app-build-evidence/runs/20261216-174914-34904/macos`, 0 new warnings in changed files).

- **2026-12-17 (Operator macOS live acceptance):** Operator completed live macOS verification of Batch 1 (including VPlayer Dolby Vision/PiP entry, resize scaling without snap-back/flicker, dark PiP window without white borders or white exit flash, smooth startup loading without post-first-frame flicker, MediaDetail/Home progress sync, pooled incremental search, and OpenSubtitles Preferences UI) and accepted Batch 1. Archived plan to `docs/exec-plans/completed/`.

## Next Step

Proceed to macOS–iOS Parity Batch 2 in a separate execution plan when scheduled.

## Open Decisions

- None for Batch 1. Batch 2 and Batch 3 scope (including macOS Home Hero inline preview strategy) will be scheduled in subsequent plans.

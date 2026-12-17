# macOS–iOS Parity Batch 2: Quality Switching, Skip Intro, Now Playing, Subtitle Parity, and Player HUD & Performance

**Status:** Completed  
**Status detail:** All 5 Batch 2 tasks implemented, post-task code review findings resolved, static/package/macOS Debug checks passed, and live macOS operator acceptance completed on 2026-12-17  
**Created:** 2026-12-17  
**Completed:** 2026-12-17  
**Plan type:** Cross-platform parity implementation (player capabilities, system integration, and playback performance)  
**Related reliability authority:** [`../../RELIABILITY.md`](../../RELIABILITY.md)  
**Related security authority:** [`../../SECURITY.md`](../../SECURITY.md)

## Objective

Synchronize the remaining iOS player capabilities and desktop playback performance optimizations into `Vanmo-macOS` so macOS matches iOS on server transcode quality switching, Skip Intro, macOS Now Playing / hardware media keys, subtitle outline weight & bitmap scaling, and high-frequency HUD rendering smoothness.

## Scope

1. **Task 1 — Playback Quality Switching & Emby/Jellyfin Transcode Session Management (`VanmoMac/Player/`):**
   - Port client-side quality selection (`PlaybackPreferences.videoQuality`, quality resolution against source height, and original-bitstream display sync) into `MacPlayerViewModel`.
   - Support hot-switching between direct-stream `MacVPlayerEngine` and HLS transcode `AVPlayer` mid-playback without losing playhead position, selected subtitle/audio preferences, or PiP teardown safety.
   - Propagate transcode `PlaySessionId` on Emby/Jellyfin playback reporting and clean up replaced, superseded, or failed transcodes via `DELETE Videos/ActiveEncodings` (mirroring iOS `2026-10-14-emby-transcode-play-session.md` and `2026-10-14-ios-quality-reload-recovery.md`).
   - Add hold-frame / frozen-clock transition guard during quality reloads and direct-stream fallback recovery if a transcode open fails.
   - Expose quality selection inside the macOS player controls / `MacPlayerTrackDrawer` using `MacDesignTokens.Cinema`.
2. **Task 2 — Skip Intro (Server Markers, Chapter Title Match, and Manual Mark) (`VanmoMac/Player/`):**
   - Resolve intro start/end windows from media-server intro markers (when provided), embedded chapter title matching (`MacVPlayerEngine.availableChapters`), and per-series manual skip-intro mark fallback (mirroring iOS `PlayerViewModel.skipIntro()`).
   - Render a cinema-dark floating `Skip Intro` pill in `MacPlayerControlsOverlay` when the playhead enters the intro window, plus an optional keyboard shortcut and Reduce Motion support.
3. **Task 3 — macOS Now Playing & Media Keys (`VanmoMac/Player/`):**
   - Add `MacNowPlayingController` backed by `MPNowPlayingInfoCenter` and `MPRemoteCommandCenter` (mirroring `Vanmo/Core/Player/NowPlayingController.swift`).
   - Publish title, series/episode subtitle, artwork, duration, elapsed playback time, and playback rate for both `MacVPlayerEngine` and `AVPlayer`.
   - Handle macOS hardware media keys and Control Center / Now Playing widget actions (play, pause, toggle play/pause, skip forward/backward 15s, scrub position, and optional next/previous track for series episodes) and clear Now Playing metadata reliably on player window close / `cleanup()`.
4. **Task 4 — Subtitle Outline Weight & Bitmap (PGS/VOBSUB) Scaling Parity (`VanmoMac/Player/`, `VanmoMac/UI/Settings/`):**
   - Port `SubtitleStyle.SubtitleOutlineWeight` (`SubtitleStylePreferences.outlineWeightKey`) into `MacSubtitleStyle` / `MacSubtitleStylePreferences`, `MacSubtitleOverlayView` text rendering, `MacTrackSelectorView` subtitle-style controls, and `MacSettingsWindowView` Subtitles pane + `MacSubtitlePreviewScene`.
   - Audit and refine bitmap subtitle (`PGS` / `VOBSUB`) scaling and placement in `MacVPlayerSubtitleMapper` and `MacSubtitleOverlayView` so bitmap frames scale proportionally to the actual video viewport and user subtitle scale across 4K, 1080p, and resized desktop windows.
5. **Task 5 — Player HUD Parity & Rendering Performance (`VanmoMac/Player/`):**
   - Extract `MacPlayerTimelineState` (`ObservableObject`, mirroring iOS `PlayerTimelineState`) to isolate 10Hz `currentTime`, `duration`, `cacheStart`, `cacheEnd`, and scrub-preview updates from `MacPlayerViewModel` so high-frequency ticks only re-render the progress bar and time labels instead of the full player view tree.
   - Upgrade `ScreenEdgeLoadingLight` (`MacPlayerView.swift`) and `MacPlayerLoadingArc` (`MacPlayerControlsOverlay.swift`) from `30fps` (`1.0 / 30.0`) to `60fps` (`1.0 / 60.0`), preserving `accessibilityReduceMotion` static fallback.
   - Add chapter list navigation (backed by `MacVPlayerEngine.availableChapters`), Previous/Next Episode HUD buttons + shortcuts (extending `MacPlayerViewModel.nextEpisode(after:)` with `previousEpisode(before:)`), and macOS AirPlay route picker integration (`AVRoutePickerView`, aligned with open decision below).

## Out of Scope

- Batch 3 library/detail/home UI work (`MEDIA SPECIFICATIONS` chips, multi-backdrop carousel, episode progress badges, persistent search history, Favorites `4K`/`Unwatched` filters, Home Hero inline preview).
- Changes to the iOS `Vanmo/` target or `VanmoCore` public APIs (unless a narrow, backward-compatible helper is strictly required).
- Changes to `project.yml` unless new system frameworks (`MediaPlayer` if not already auto-linked) or shared files are required; if touched, regenerate via `xcodegen generate`.

## Verification Steps and Required Evidence

1. `./scripts/check-harness-docs.sh` — 0 failures.
2. `./scripts/check-cloud-sync-multiplatform-scope.sh` (includes `./scripts/check-architecture-guards.sh`) — 0 failures.
3. `swift test --package-path Packages/VanmoCore` — confirm 0 new regressions (note pre-existing unsigned Keychain skip / `BoxOAuthTests` baseline if reproduced).
4. `./scripts/check-app-build.sh macos` — isolated macOS Debug compile passes with 0 errors and 0 new warnings in changed files.
5. `post-task-code-reviewer` subagent review of the final diff, addressing justified findings and re-verifying.
6. Live macOS operator walk via `./run_device.sh --macos` confirming:
   - Emby/Jellyfin quality switch (`Original` → transcoded HLS → `Original`) with lip sync, clean `ActiveEncodings` teardown, and direct fallback safety.
   - Skip Intro pill appearance and jump on a series with chapter/marker intro.
   - macOS Control Center / Now Playing metadata & hardware media-key play/pause/skip, plus clean clear on window close.
   - Subtitle outline weight live update (Preferences + in-player) and PGS/VOBSUB bitmap subtitle scaling across window resize.
   - Smooth 60fps loading perimeter glow, chapters jump, and prev/next episode switching without timeline-driven UI stutter.

## Risks and Blockers

- **Hot engine swap (`MacVPlayerEngine` ↔ `AVPlayer`) during quality switching:** Must tear down active PiP cleanly, preserve resume offset (`timeOrigin` for relative HLS transcode clocks), avoid leaking `PrefetchProxy` tokens, and keep `MacAVPlayerView` / `MacVPlayerView` surface lifecycle isolated.
- **Emby transcode cleanup on rapid switching or window close:** `DELETE Videos/ActiveEncodings` must run for superseded reloads as well as normal stop, without blocking main-thread window teardown.
- **Now Playing command retention:** `MPRemoteCommandCenter` targets must be removed on `cleanup()`/`deinit` so closed player windows do not retain `MacPlayerViewModel` or hijack media keys from other apps.
- **Figma & UI fidelity:** Before adding new HUD controls (quality picker, chapters, prev/next episode, AirPlay, Skip Intro), consult `docs/FRONTEND.md`, Figma `Vanmo-MacOS` (`O75W1XT1Q0btSrepDwEx39`), and `.agents/skills/ui-ux-pro-max/SKILL.md` so the `980×92` bottom control deck and `300px` glass drawer stay uncluttered.

## Progress Log

- **2026-12-17:** Created Batch 2 execution plan after completing and archiving Batch 1 (`docs/exec-plans/completed/2026-12-16-macos-ios-parity-batch-1.md`, commit `6ae3511`).
- **2026-12-17 (Implementation):** Implemented all 5 Batch 2 tasks across `VanmoMac/`, `Packages/VanmoCore/Sources/VanmoCore/Localization/L10nTable.swift`, `ARCHITECTURE.md`, `docs/FRONTEND.md`, and regenerated `Vanmo.xcodeproj` via `xcodegen generate`:
  1. **Task 1 (Playback Quality Switching & Transcode Session Management):** Added `MacHlsSegmentFixServer.swift` + `MacEmbyHlsResourceLoader` (mirroring iOS `HlsSegmentFixServer` using `VanmoCore` `EmbyHlsPlaylist`, `HlsTranscodePrimer`, `HlsPrimedSegmentStore`, `MpegTsTiming`), `AVReadyContinuationGate` and `AVPlayerItemVideoOutput` frame capture on `MacPlayerViewModel`, `MacVPlayerEngine.currentThumbnail()` / `hasRenderedVideoFrame`, hot swap between `MacVPlayerEngine` and `AVPlayer` with `MacQualityHoldFrame` hold-frame cover, `playbackTimeOrigin` clock reconciliation, `EmbyPlaybackSession` `PlaySessionId` propagation & `DELETE Videos/ActiveEncodings` cleanup, transcode-to-direct fallback recovery, and `Quality` tab + top header pill in `MacPlayerTrackDrawer` / `MacPlayerControlsOverlay`.
  2. **Task 2 (Skip Intro):** Integrated `EmbyIntroMarkerFetcher` / `PlexIntroMarkerFetcher`, chapter title matching, and `IntroSkipStore` per-media manual mark (`markIntroEnd()` / `clearManualIntroEnd()`) into `MacPlayerViewModel`; added cinema-dark amber `MacPlayerSkipIntroButton` above the bottom deck (with Reduce Motion support and scrub/popover suppression), `S` shortcut, and `MacAppState` / `VanmoMacApp` Playback menu item.
  3. **Task 3 (macOS Now Playing & Media Keys):** Added `MacNowPlayingController.swift` using `MPNowPlayingInfoCenter` (`nowPlayingInfo` + `playbackState`) and `MPRemoteCommandCenter` (play, pause, toggle play/pause, skip ±15s, scrub position, previous/next track), artwork loading, seek hold-clock protection, and reliable teardown in `MacPlayerViewModel.cleanup()`.
  4. **Task 4 (Subtitle Outline Weight & Bitmap Scaling Parity):** Ported `MacSubtitleOutlineWeight` (`None / Light / Medium / Heavy`) into `MacSubtitleStyle` / `MacSubtitleStylePreferences`, `MacSubtitleOverlayView` (text + attributed text shadows + `richAttributedText` attachment fallthrough), `MacPlayerTrackDrawer`, `MacSettingsViewModel`, and `MacSettingsWindowView` (`Subtitles` + `Appearance` panes and live `MacSubtitlePreviewScene` preview); refined `MacVPlayerSubtitleMapper` and `MacBitmapSubtitleView` (`GeometryReader` + canvas/rect proportional scaling across 4K/1080p/480p and resized desktop windows).
  5. **Task 5 (Player HUD Parity & Rendering Performance):** Extracted `MacPlayerTimelineState` to isolate 10Hz `currentTime` / `duration` / `cacheStart` / `cacheEnd` / `scrubPreview*` updates into `MacPlayerScrubberTimelineView`, `MacPlayerTimeDisplayView`, `MacPlayerSkipIntroButton`, and `MacPlayerChaptersPopover`; upgraded `ScreenEdgeLoadingLight` and `MacPlayerLoadingArc` to 60fps (`1.0 / 60.0`, preserving `accessibilityReduceMotion`); added `MacPlayerChaptersPopover` (with manual intro mark/clear), Prev/Next Episode transport buttons + `[` / `]` shortcuts + Playback menu commands, and `MacAirPlayRouteButton` (`AVRoutePickerView` with video AirPlay restricted to compatible `AVPlayer` HTTP(S) streams and non-blocking audio-only notice on `VPlayer`).
- **2026-12-17 (Post-task review & verification):** Ran code review subagent across all Batch 2 changes and resolved 1 Critical + 2 Important + 4 Minor findings: raised `MacHlsSegmentFixServer.sourceCacheLimit` from `512` to `32_768` so long VOD `.m3u8` playlists never evict active segments; reset `avPictureInPicture.tearDown()` and PiP flags before switching `activeEngineKind = .vplayer`; updated `currentEpisodeID`/`item`/`mediaGeneration` before async cleanup in `playEpisode(_:)` to prevent re-entrant double switches and refreshed Now Playing metadata on switch error; used `self.videoQuality` in `makeAVPlayerItem`; suppressed `MacPlayerSkipIntroButton` when `showChaptersPopover` is open; added missing BDMV localization key to `L10nTable.swift` and updated `ARCHITECTURE.md` & `docs/FRONTEND.md`.
- **Verification evidence (post-review):**
  - `xcodegen generate` — regenerated `Vanmo.xcodeproj` cleanly.
  - `./scripts/check-harness-docs.sh` — PASS (0 failures).
  - `./scripts/check-cloud-sync-multiplatform-scope.sh` (includes `./scripts/check-architecture-guards.sh`) — PASS (0 failures).
  - `swift test --package-path Packages/VanmoCore` — 400 executed: 399 passed, 1 skipped (`PlexAuthTests.testPlexCredentialStoreRoundTripsPerConnectionToken` in unsigned test process), 0 failures (note: an earlier run reproduced the pre-existing `BoxOAuthTests.testConcurrentRefreshIsCoalescedIntoOneOperation` timing race before passing on rerun).
  - `./scripts/check-app-build.sh macos` — PASS (`xcodebuild_exit=0`, `product_present=yes`, evidence `build/app-build-evidence/runs/20261217-104801-55672/macos`, 0 errors and 0 new warnings in changed files).

- **2026-12-17 (Operator macOS live acceptance):** Operator completed live macOS verification via `./run_device.sh --macos` across all Batch 2 parity flows (Emby/Jellyfin quality switching with transcode `PlaySessionId` & `ActiveEncodings` cleanup, Skip Intro, macOS Now Playing / hardware media keys, subtitle outline weight & PGS/VOBSUB bitmap scaling, 60fps loading glow, chapters, prev/next episode, and AirPlay route picker) and accepted Batch 2. Archived plan to `docs/exec-plans/completed/`.

## Next Step

Proceed to macOS–iOS Parity Batch 3 in a separate execution plan when scheduled.

## Open Decisions

- **Quality & Chapters HUD placement (Resolved):** Add `画质` (`Quality`) as a segmented tab in `MacPlayerTrackDrawer` (`音轨 | 字幕 | 画质 | 选集`, keeping `300px` Figma `169:942` drawer geometry) paired with a quick `画质` pill in `topFloatingHeader`; expose `章节与片头` (`Chapters & Intro`) via a `list.bullet` button in `rightUtilityCluster` opening a compact glass popover above the bottom control deck.
- **macOS AirPlay (`AVRoutePickerView`) scope (Resolved):** Keep `MacAirPlayRouteButton` (`AVRoutePickerView`) visible in `rightUtilityCluster` for both `MacVPlayerEngine` and `AVPlayer`; bind `picker.player` for video AirPlay only on compatible `AVPlayer` HTTP(S) MP4/HLS streams, and allow AirPlay audio route picking on `VPlayer` while displaying a non-blocking cinema notice when opening routes on non-video-AirPlay streams.

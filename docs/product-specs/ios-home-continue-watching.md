# iOS Home Continue Watching Inline Preview

**Product area:** Vanmo iOS Home (`LibraryView`)

**Status:** Completed

## Scope

Replaces the legacy Home top `CatHeroCard` and small horizontal continue-watching cards with an edge-to-edge Continue Watching inline-preview pager modeled after the Apple TV Home showcase while preserving Vanmo's Black Cat / Liquid Glass aesthetic (`CatDesign` and `Black Cat Tokens`).

## User-Visible Behavior

1. **No Hero or Sync Status Pill:**
   - The legacy `CatHeroCard` at the top of `LibraryView` and the `serverStatusPill` ("已同步") are removed.
   - A compact floating search pill or search button remains accessible at the top of Home to trigger `AppState.focusSearch()`.
2. **Continue Watching Visibility:**
   - When there is no watch history (`recentlyPlayed.isEmpty`), the entire Continue Watching module is hidden.
3. **Edge-to-Edge Portrait Pager with Parallax (Over Half Screen):**
   - Occupies more than half of the screen height (edge-to-edge across the top, extending under the status bar with top legibility scrim and bottom seamless fade into `CatDesign.bgObsidian`), followed by a 5-dot page indicator and lower Library sections (`Favorites`, `Folder Bookmarks`, `Collection Folders`, `Scanned Libraries`).
   - Supports continuous scroll parallax matching `MediaDetailView` (pulling down stretches the pinned hero artwork upward to the top edge; scrolling up applies 0.42x parallax offset and smooth opacity fade while respecting Reduce Motion).
   - Displays at most 5 pages (`recentlyPlayed.prefix(5)`).
   - Pulling left past the last page beyond an elastic resistance threshold triggers navigation to the secondary full watch-history screen (`LibraryContinueWatchingListView`).
4. **Portrait Posters, Title Logo, and Detail Navigation:**
   - Each page displays a portrait poster (`seriesPosterURL` for `.tvEpisode` items, `posterURL` for movies/shows, or a portrait poster fallback container for local videos lacking a poster) rather than an episode still.
   - Title area displays the media's Logo image (`MediaTitleLogoView`, resolving `logoURL` including parent series logo and `MetadataCache` fallback) when available, falling back smoothly to the display title text.
   - Tapping the item opens its media detail page (`MediaDetailView` resolved to the parent `.tvShow` for `.tvEpisode` items, or `ScannedShowDetailView` for scanned episodes), never starting full-screen playback directly.
5. **1.5-Second Dwell Inline Playback & Seamless Single-Engine Promotion:**
   - Dwelling on the visible page for more than 1.5 seconds begins playback from the saved resume position (silent by default) with silent loading (no perimeter glow animation) until the first video frame renders.
   - On failure, inline playback clears silently back to the portrait poster with no alert or retry button (re-triggered only by paging away and back).
   - Inline playback fills the edge-to-edge hero frame (`aspectFill`, `.fill`) over the blurred portrait poster fallback backdrop; `VPlayer.systemVideoLayer` stays mounted so Dolby Vision passthrough content renders properly inline.
   - Inline playback shows: Mute/Unmute toggle (muted by default) at top-left below the floating `"媒体库"` header, Fullscreen button at top-right below the Search button (never exceeding the header row), and a full-width read-only progress bar whose position and size remain identical across idle, loading, and playback states (horizontally swiping or tapping the progress bar opens full-screen `PlayerView`; no center Play/Pause button).
   - Tapping Fullscreen (or swiping the progress bar) promotes the active playback engine (`VPlayerEngine` or `AVPlayerEngine`) and `PrefetchProxy` session seamlessly into full-screen `PlayerView` without re-opening or re-buffering, resetting scale mode to `.fit` while unmuting audio and enabling history persistence, Now Playing, and PiP.
   - Inline preview playback itself does not write watch history, disables automatic PiP from creation (`startsAutomaticallyFromInline = false`, plus synchronous stop on `UIApplication.willResignActiveNotification` and `.willStart` interception), and does not claim `MPNowPlayingInfoCenter`.
   - Inline playback immediately stops and releases the engine and prefetch session as soon as the user triggers any scroll/pan gesture in any direction (vertical scroll up/down, horizontal pager swipe, or lower row horizontal scroll), scrolls the hero out of primary focus, switches tabs, pushes any destination or presents a sheet, or leaves active foreground (`willResignActive` / `didEnterBackground` / `scenePhase != .active`).

## Figma

Vanmo iOS Figma `miM6YTQAnerz6SgkkYZMjo`, page `Black Cat Redesign` (`656:2`), frames `21`–`24b`.

## Acceptance

- Figma design frames created and visually reviewed prior to implementation.
- `VanmoCore` tests pass for portrait/series poster resolution.
- iOS Simulator Debug compile and interactive `run_device.sh --simulator` walk with screenshots verify layout, Day/Night legibility, 1.5s dwell silent inline playback, scroll parallax, title logo rendering, below-header Mute/Fullscreen + fixed progress bar (without center play/pause or perimeter glow), video-over-blur playback, immediate scroll-gesture interruption cleanup, and seamless fullscreen handoff.
- Physical-device manual acceptance passed across multi-round iPhone runs (`.fill` inline playback, zero-PiP inline backgrounding, and lazy fullscreen PiP).

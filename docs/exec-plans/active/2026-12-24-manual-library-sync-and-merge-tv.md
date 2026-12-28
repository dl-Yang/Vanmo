# Manual Library Sync & Merge into TV Show (iOS + macOS)

**Status:** In progress  
**Created:** 2026-12-24  
**Platforms:** `VanmoCore`, `Vanmo` (iOS), `Vanmo-macOS` (macOS)  
**Design source (Black Cat Redesign):**
- iOS Figma file `miM6YTQAnerz6SgkkYZMjo`, page `Black Cat Redesign` (`656:2`), frames `25–29`:
  - `964:1823` (`25 · First Sync — Select Content (Night)`)
  - `964:1928` (`26 · Sync Choice — Merge into TV Sheet (Night)`)
  - `964:1970` (`27 · Merge into TV — Name & Reorder (Night)`)
  - `964:2067` (`28 · Reorder Dialog & Sync States (Night)`)
  - `964:2103` (`29 · First Sync — Select Content (Day Mode)`)
- macOS Figma file `O75W1XT1Q0btSrepDwEx39`, page `Black Cat Redesign` (`144:2`), frames `01–04`:
  - `221:1224` (`Vanmo macOS — 01 First Sync Select Content (Night)`)
  - `221:1351` (`Vanmo macOS — 02 Sync Choice Merge into TV (Night)`)
  - `221:1397` (`Vanmo macOS — 03 Merge into TV & Reorder (Night)`)
  - `221:1507` (`Vanmo macOS — 04 First Sync Select Content (Day Mode)`)

## Objective & User-Visible Outcome

Redesign the `同步（扫描）到媒体库` workflow on both iOS and macOS exclusively for non-metadata file/cloud connections (`ConnectionType.requiresManualDirectorySync == true`):

1. **First connect (`首次同步入库`):** After saving/signing in to a file/cloud connection, replace automatic `shallowRoot` scanning with an interactive content selector where users can cross-folder select one or more videos and/or folders (with a Skip action).
2. **Sync mode choice:** Submitting the selection asks whether to import by folder structure (`不合并，按目录结构入库`, recognizing strict `Show/Season/video` hierarchies as TV shows and importing all other videos as movies) or merge them into a single **Season 1** TV show (`合并为电视剧`). Single-folder selections prefill the folder name as the editable show title.
3. **Merge into TV (`待合并为电视剧`):** Shows an icon-only (no cover image) list in selection order. Users can drag items or enter a target position to reorder immediately, and edit the show title with a clear notice that the title drives poster/logo/backdrop/overview metadata lookup.
4. **Metadata isolation:** Merged episodes are **not** individually enriched against Wikidata/Fanart.tv; they keep their filename and video frame cover (or Baidu Netdisk official thumbnail). Only the user-confirmed final show title triggers a single TV-show metadata lookup.
5. **Second/repeat sync (`二次扫描`):** Saved file/cloud connections reuse the same selector workflow. Merging the same show name (same connection, case-insensitive trimmed match) replaces its episode list with the new selection (add/remove/reorder). Unselected library items remain intact. Videos at the same path that already have resolved metadata skip duplicate metadata fetches.
6. **Full detail page:** Tapping a manually merged TV show opens the existing full detail view (`MediaDetailView` / `MacMediaDetailView`) showing show poster, logo, backdrops, overview, cast, and Season 1 episodes.

## Scope & Out-of-Scope

**In scope:**
- All connections where `ConnectionType.requiresManualDirectorySync == true` (SMB, FTP, SFTP, WebDAV, AList, fnOS, local folder, Baidu Netdisk, Google Drive, OneDrive, Box, pCloud, Yandex.Disk, etc.).
- Removal of automatic episode clustering (`EpisodeClusterPlanner`) on manual/file-connection scans so unmerged videos are always imported as `.movie`.
- `VanmoCore` grouping (`ManualTVShowKey`), sync service (`ManualLibrarySyncService`), metadata isolation (`LibraryMetadataEnricher`), refresh support (`MetadataRefreshCoordinator`), and unit tests.
- Dual-platform Figma frames in the existing `Black Cat Redesign` theme.
- Dual-platform SwiftUI selection, choice, merge/reorder flows, first-connect wiring, repeat-sync entry points, and full detail-page reuse (`MediaDetailView` / `MacMediaDetailView`).
- Localization entries in `L10nTable.swift` and product-spec / architecture doc updates where boundaries or behavior change.

**Out of scope:**
- Media servers and streaming protocols with server metadata (`Emby`, `Jellyfin`, `Plex`, `IPTV`, `DLNA`) — unchanged.
- Multi-season manual merging (explicitly Season 1 only).
- SwiftData schema migration (reuses existing `MediaItem.seriesId` with `manual-tv:` prefix under `VanmoSchemaV1`).
- CloudKit schema changes.

## Confirmed Product Decisions (2026-12-25)

1. **First-connect scan depth:** Re-enable automatic `shallowRoot` scanning on first connect (`hasLocalMediaItems == false`) with `depth 0` + `depth 1`, and probe one extra level (`depth 2`) into season subfolders of top-level non-category show folders without pruning deeper items. Reconnects with local items stay connect-only (`resumeCovers` if posters are missing).
2. **File structure & non-matching files:** Only strict `Show (optional year)/Season/video` hierarchies are classified as `.tvEpisode` (multi-season shows grouped under the show root directory; episodes ordered via `localizedStandardCompare`). Root and ordinary-folder videos are imported as `.movie` without filename-based episode clustering.
3. **Relationship with manual sync/merge UI:** Keep the manual content selector, Season 1 merge, drag/position reorder UI, and detail-view reuse for repeat/manual sync. Both automatic scanning and unmerged manual sync recognize strict multi-season TV folders.
4. **Wikidata matching strategy:** Fix trailing `(YYYY)`/`（YYYY）` stripping, preserve TV folder years, validate `P31` + `P580`/`P577` release years (rejecting `>= 2` year mismatches), support direct `Q\d+` input and `haswbstatement` external-ID lookup, search `zh`/`en`/`ja`/`ko`, and add a conditional Wikipedia `wikibase_item` discovery fallback without third-party translation APIs or hardcoded unverified aliases.

## Confirmed Product Decisions (2026-12-24)

1. Unmerged folder/video sync imports all videos as `.movie` and removes automatic episode clustering.
2. Repeat merge matches an existing merged show by `(connectionId + trimmed lowercased showTitle)` and replaces its episode list (add/remove/reorder).
3. Repeat sync is incremental: unselected library items outside the matched merged show are preserved.
4. Merged TV shows reuse the full `MediaDetailView` / `MacMediaDetailView` (poster, logo, backdrops, overview, cast, Season 1 episodes).
5. Figma designs stay in the existing `Black Cat Redesign` theme on both iOS (`miM6YTQAnerz6SgkkYZMjo`) and macOS (`O75W1XT1Q0btSrepDwEx39`).

## Implementation Checklist

- [x] Confirm requirements and resolve conflicts with operator.
- [x] Run `ui-ux-pro-max` design-system brief.
- [x] Create iOS (`964:1823`–`964:2103`) and macOS (`221:1224`–`221:1507`) Figma frames and audit node bounds/text/fonts.
- [x] Implement `VanmoCore` layer:
  - `ManualTVShowKey` and cross-folder grouping in `ScannedShowGrouping.swift`
  - `ManualLibrarySyncService.swift` (selection expansion, default title, reorder helper, diff summary, `syncAsMovies`, `syncMergedTVShow`, metadata copy-forward)
  - Disable auto-clustering in `MediaScanner.swift`
  - Skip auto-scan on first connect in `LibraryScanTrigger.swift`
  - Protect manual episode `posterURL` and skip per-episode enrichment in `LibraryMetadataEnricher.swift`
  - Enable detail refresh for manual merged shows in `MetadataRefreshCoordinator.swift`
  - Unit tests in `ManualLibrarySyncTests.swift` and updated `LibraryScanIdentificationTests.swift`
- [x] Reuse full detail view for manually merged TV shows:
  - `Vanmo/Features/Library/Views/MediaDetailView.swift` (load Season 1 local episodes, play real `MediaItem`, propagate show metadata)
  - `VanmoMac/UI/MediaDetail/MacMediaDetailStore.swift` (mirror iOS behavior)
  - Route manual merged shows to `MediaDetailView` / `MacMediaDetailView` in `LibraryView.swift`, `ScannedLibraryListView.swift`, `MacLibraryHomeView.swift`, and `MacScannedLibraryListView.swift`
- [x] Wire iOS first-connect and repeat-sync UI:
  - `Vanmo/Features/Browser/ViewModels/BrowserViewModel.swift` (replace `shallowRoot` auto-scan with `pendingFirstSyncRequest` consumed on `onDismiss`, expose sync helpers)
  - New `Vanmo/Features/Browser/Views/ManualLibrarySyncSheet.swift` (3-step flow: cross-folder multi-select → merge choice sheet → name + drag/input reorder + diff summary + empty/loading/error/retry states)
  - Wire entry points in `BrowserView.swift`
- [x] Wire macOS first-connect and repeat-sync UI:
  - `VanmoMac/UI/Browser/ViewModels/MacConnectionsViewModel.swift` (mirror iOS flow)
  - New `VanmoMac/UI/Browser/Views/MacManualLibrarySyncSheet.swift` (centered modal with dual-pane selection + cart, choice step, name + drag/inline position reorder + diff summary + 5-state coverage)
  - Wire entry points in `MacConnectionsBrowseView.swift`, `MacSidebarView.swift`, and `VanmoMacRootView.swift`
- [x] Add all new UI strings to `Packages/VanmoCore/Sources/VanmoCore/Localization/L10nTable.swift`.
- [x] Regenerate Xcode project with `xcodegen generate`.
- [x] Update `docs/product-specs/library-scan.md` and `ARCHITECTURE.md` to reflect the new manual sync flow and `manual-tv:` grouping boundary.
- [x] Run automated verification matrix and post-task code review, fix justified findings, and re-verify (visual/real-device walks remain open).

## Verification Steps & Required Evidence

1. **Shared package tests:** `swift test --package-path Packages/VanmoCore`
2. **Static architecture & CloudKit guards:** `./scripts/check-cloud-sync-multiplatform-scope.sh` and `./scripts/check-architecture-guards.sh`
3. **Harness docs check:** `./scripts/check-harness-docs.sh`
4. **Serial app Debug compiles:**
   - `./scripts/check-app-build.sh ios-simulator`
   - `./scripts/check-app-build.sh macos`
5. **Visual / UI verification:**
   - iOS Simulator walk via `./run_device.sh --simulator` with `simctl` screenshots covering first-sync selection (Night & Day), merge choice sheet, drag/input reorder, merged show full detail view, and repeat-sync diff.
   - macOS build/launch via `./run_device.sh --macos` and operator/visual verification of the modal flow and full detail view.
6. **Real-source acceptance (manual):** Verify Baidu Netdisk official thumbnail preservation vs non-Baidu keyframe cover on merged episodes, plus Emby/Plex/Jellyfin regression check confirming unchanged behavior.
7. **Code review:** Run `post-task-code-reviewer` against the final diff and resolve justified findings.

## Risks & Blockers

- **Visual inspection of Figma screenshots:** Local downloaded previews under `build/figma-sync-design/` hit read permission restrictions in this session; structural/font/bounds audits passed via `use_figma`, and screenshots are hosted for operator review.
- **Pre-existing `EpisodeClusterPlanner` tests:** `EpisodeClusterPlanner.swift` and its unit tests remain in `VanmoCore` for reference, though `MediaScanner` no longer invokes it. Confirm later whether to remove dead code in a separate cleanup.
- **Metadata cache freshness on title edits:** Changing a show's title creates a new `manual-tv:<title>` key and fetches metadata for the new name; old unreferenced cache entries remain until manual cache clear.
- **Real-device & Baidu Netdisk verification:** Simulator compiles and unit tests do not prove real Baidu official thumbnail fetching or signed CloudKit behavior.

## Progress Log

- **2026-12-24:** Confirmed all 5 product decisions with the user (no auto-clustering, match repeat merge by connection + trimmed title, incremental repeat sync, reuse full `MediaDetailView`/`MacMediaDetailView`, Black Cat Redesign Figma theme).
- **2026-12-24:** Ran `ui-ux-pro-max` design-system search and created 5 iOS Figma frames (`964:1823`–`964:2103`) and 4 macOS Figma frames (`221:1224`–`221:1507`); `use_figma` audits confirmed `badTexts: []`, `outOfBounds: []`, and `Inter` + `Noto Sans SC` fonts across all 9 frames.
- **2026-12-24:** Implemented `VanmoCore` layer (`ScannedShowGrouping.swift`, `ManualLibrarySyncService.swift`, `MediaScanner.swift`, `LibraryScanTrigger.swift`, `LibraryMetadataEnricher.swift`, `MetadataRefreshCoordinator.swift`) plus `ManualLibrarySyncTests.swift`. Verified with `swift test --package-path Packages/VanmoCore`: 437 executed, 1 skipped (unsigned Keychain test), 0 failures.
- **2026-12-24:** Created this governing execution plan per `docs/PLANS.md` before continuing with iOS/macOS detail-view reuse and sync UI implementation.
- **2026-12-24:** Completed full detail-view reuse (`MediaDetailView.swift`, `MacMediaDetailStore.swift`, routing in `LibraryView.swift`, `ScannedLibraryListView.swift`, `MacLibraryHomeView.swift`, `MacScannedLibraryListView.swift`), iOS/macOS manual sync UI (`ManualLibrarySyncSheet.swift`, `MacManualLibrarySyncSheet.swift`), ViewModel/entry-point wiring, `L10nTable.swift` localization, `xcodegen generate`, `ARCHITECTURE.md`, and `docs/product-specs/library-scan.md` updates.
- **2026-12-24:** Ran post-task code review and resolved all justified High/Medium/Low findings: switched `openManualSyncService` to `try?` for OAuth/passwordless connections; passed `PersistentIdentifier` (`thumbnailItemIDs`) into `@MainActor runPostSyncTasks`; cleared stale movie metadata & remote posters when switching an item into a merged TV show (covered by unit test); fixed macOS single/double-tap conflict; routed remaining macOS sidebar/context-menu entries to `presentManualSync`; switched first-connect sheet launch from `sleep` to `onDismiss` (`consumePendingFirstSync`); prevented inserting phantom `tvShow` rows on local-folder merged shows; cached `diffSummaryIfExisting` and refreshed `existingRecordKeys` before commit; added missing L10n keys and task cancellation on dismiss.
- **2026-12-24:** Post-fix verification passed: `./init.sh` (`VanmoCore` 437 executed, 1 skipped, 0 failures; CloudKit/architecture/Harness guards 0 failures), `./scripts/check-app-build.sh ios-simulator` (`20261224-155240-67103`), and `./scripts/check-app-build.sh macos` (`20261224-155318-67316`). Visual Simulator/macOS walks and real Baidu Netdisk thumbnail acceptance remain open before closing this plan.
- **2026-12-24:** Ran live iOS Simulator walk via `./run_device.sh --simulator 0811807F-3DD6-4DF5-B5B3-C734ABC76F1F` + `idb` + `simctl` screenshots against existing OAuth `Box` connection: confirmed OAuth `Box` opens via manual sync sheet (validating `try?` Keychain fix), folder navigation, Select All, Step 2 merge choice, Step 3 icon-only list (no overlap between `arrow.up.arrow.down` button and system `EditMode` drag handle — Low #14 visually cleared), direct position alert moving `#3 · L.mp4` to `#1`, enabled commit CTA after entering show title, and single-folder `Movies` selection prefilling `Movies` as the default show title. Fixed disabled primary CTA contrast in both `ManualLibrarySyncSheet.swift` and `MacManualLibrarySyncSheet.swift` (updated from dark `catSilhouette` on `textDim.opacity(0.4)` to `textMuted`/`secondaryText` on `surfaceRowSubtle` with a `0.8` pt `strokeGlass` border, so it stays readable while staying visually distinct from adjacent clickable `surfacePill` secondary buttons). Following the focused post-task code review, extracted shared `canAdvanceFromSelection` and `canCommitMerge` computed properties to keep visual state and `.disabled(...)` in sync (including `isExpanding` / `isSaving`), and added `.lineLimit(1)` + `.minimumScaleFactor(0.85)` to the iOS Step 3 commit button. Re-verified isolated Debug builds: `./scripts/check-app-build.sh ios-simulator` (`20261224-160437-73328`) and `./scripts/check-app-build.sh macos` (`20261224-160457-73445`); `./run_device.sh --macos` previously built and launched `Vanmo-macOS` successfully. Note: `xcrun simctl ui appearance light` did not switch the in-app theme because `VanmoApp` applies `.preferredColorScheme(theme.preferredColorScheme)`. Remaining open before closing plan: interactive macOS modal walk (Window/AX inspection via System Events returned empty in this headless turn), Day Mode screenshot via in-app appearance switch, live commit walk of repeat-sync diff & merged show `MediaDetailView`/`MacMediaDetailView`, real Baidu Netdisk official thumbnail check, and Emby/Plex/Jellyfin regression check.

- **2026-12-25:** Re-confirmed all 4 requirement decisions with the user and implemented auto shallow-root scan with season-folder probing, strict `Show (optional year)/Season/video` TV recognition (with multi-season grouping and comprehensive season-folder variants), unmerged manual sync TV recognition, and Wikidata matching fixes/fallbacks:
  - `MediaIdentificationPipeline.swift`: preserved TV directory years, added full-width `（YYYY）` support to `parseTitleYear`, added `isCategoryRootFolder`, `parseSeasonNumber(from:)` (EN/specials/ZH numerals/JA/KO/1–2 digits, rejecting 3+ digits), and `parseStrictTVShowEpisode(directoryPath:)`.
  - `FileNameParser.swift`: trimmed dangling trailing `(` and `（` after year extraction so `Movie (2019).mkv` and `盗梦空间（2010）.mp4` parse clean titles.
  - `ScannedShowGrouping.swift`: grouped strict multi-season episodes by their show root directory instead of individual season folders.
  - `LibraryScanTrigger.swift`, `ScanTypes.swift`, `MediaScanner.swift`, `ManualLibrarySyncService.swift`: restored first-connect `.shallowRoot` auto-scan (`depth 0 + depth 1`, `allowSeasonFolderProbe = true` probing season subfolders at `depth 2` without pruning); classified strict TV directories as `.tvEpisode` (ordered via `localizedStandardCompare`, ignoring sample releases before numbering) and all other videos as `.movie` without filename clustering; extended unmerged `syncAsMovies` to recognize strict TV structures while preserving manual Season 1 merge.
  - `BrowserViewModel.swift`, `MacConnectionsViewModel.swift`, `ManualLibrarySyncSheet.swift`, `MacManualLibrarySyncSheet.swift`, `L10nTable.swift`: removed forced first-connect manual sync modal on save/OAuth so connections enter `connectAndScan` automatically while retaining manual sync entry points, and updated Step 2 unmerged copy + localization.
  - `WikidataClient.swift` & `LibraryMetadataEnricher.swift`: stripped trailing `(YYYY)`/`（YYYY）` suffixes, supported direct `Q\d+` input, passed `target.tmdbID` for `haswbstatement` external-ID lookup (`P4983`/`P4947`/`P345`), expanded search languages to `zh`/`en`/`ja`/`ko`, validated `P31` + `P580`/`P577` years (`>= 2` mismatch rejected, `±1` fallback), and added conditional Wikipedia `wikibase_item` discovery fallback (8s timeout, clean-miss safe).
  - Updated `ARCHITECTURE.md`, `docs/product-specs/library-scan.md`, `docs/design-docs/wikidata-title-matching.md`, and unit tests (`LibraryScanIdentificationTests.swift`, `MediaScannerTests.swift`, `ManualLibrarySyncTests.swift`, `FanartAndWikidataTests.swift`).
  - Verification passed: `./init.sh` (`VanmoCore` 443 executed, 1 skipped, 0 failures; CloudKit/architecture/Harness guards 0 failures), `./scripts/check-app-build.sh ios-simulator` (`20261225-153109-42768`), and `./scripts/check-app-build.sh macos` (`20261225-153222-43208`).
- **2026-12-25 (review fixes):** Ran `post-task-code-reviewer` (`generalPurpose` read-only review) and resolved all 3 High blockers plus justified Medium/Low items:
  - High #1 (`ManualLibrarySyncService.existingManualShowItems`): restricted matching to `item.seriesId == targetSeriesId` so manual Season 1 merges never delete or pollute same-name strict auto-scanned TV shows (`seriesId == nil`).
  - High #2 (`WikidataClient.searchWikipediaFallbackQID`): required normalized title/alias relevance against the Wikipedia page title or target Wikidata entity (`props=labels|aliases|claims`) before accepting a QID, preventing unrelated full-text hits from matching.
  - High #3 (`ManualLibrarySyncService.syncAsMovies`): extracted `clearStaleMediaMetadata(from:clearYear:)` and cleared stale TV metadata/remote posters on `.tvEpisode -> .movie` downgrades so movie metadata lookup is no longer skipped.
  - Medium #4 (`ManualLibrarySyncService.syncAsMovies`): combined existing non-manual `.tvEpisode` items in the same directory when computing `episodeNumber` so incremental partial selections keep stable numbering.
  - Medium #5 (`MediaItemFactory.applyIdentification`): cleared residual `manual-tv:` `seriesId` when an automatic scan re-identifies a previously manually merged file.
  - Medium #6 (`WikidataClient`): ordered validation priority `.exactYear > .unknownYear > .nearYear > .rejected`, capped per-language checks at 4 with total budget 12, and shared `checkedQIDs` with the Wikipedia fallback.
  - Medium #7 (`MediaScanner.swift`, `MediaIdentificationPipeline.swift`): excluded season folders from being probed as show roots (`Season 01/01`) or matched as `showFolder` in `parseStrictTVShowEpisode`.
  - Medium #8 (`WikidataClient`): rethrew `CancellationError` / `URLError(.cancelled)` in external-ID and Wikipedia fallbacks.
  - Medium #9 (`MacMediaDetailStore.swift`): switched `manualEpisodesByID` to `Dictionary(_:uniquingKeysWith:)`.
  - Low #10/#11/#12: synced `docs/design-docs/index.md` and plan copy, removed unused old unmerged L10n keys, enforced paired half-width/full-width parentheses in `parseTitleYear` and reused it in `WikidataClient.stripTrailingYear`, and added unit tests covering all fixes.
  - Re-verification passed: `./init.sh` (`VanmoCore` 446 executed, 1 skipped, 0 failures; CloudKit/architecture/Harness guards 0 failures), `./scripts/check-app-build.sh ios-simulator` (`20261225-153827-44308`), and `./scripts/check-app-build.sh macos` (`20261225-153853-44469`).

## Open Decisions

- None blocking implementation. Follow-up cleanup option: removing unused `EpisodeClusterPlanner.swift` can be decided separately after manual sync verification completes.

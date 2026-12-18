# Frontend

This document defines stable UI expectations for Vanmo's SwiftUI applications.

## Source of Truth

- Figma is the visual source of truth for UI work. Select the correct iOS or macOS design before implementation.
- If a required screen or state is absent, design it in Figma before coding it.
- Match the repository's existing components, assets, typography, spacing, color tokens, and motion before introducing a new pattern.
- Record visual verification against the relevant Figma frame; code existence is not design-fidelity evidence.
- For the iOS "Black Cat Redesign" (Figma `miM6YTQAnerz6SgkkYZMjo`, node `656:2`), all iOS screens share the `CatDesign` obsidian/amber glass token set (`Vanmo/Shared/Theme/CatDesignTokens.swift`), custom Figma SVG assets in `Vanmo/Resources/Assets.xcassets/` (including `CatEyeStatus.svg` from `659:9`, `CatPerchingPlayTopRight.svg`, `CatLGMoreDots.svg`, the four `CatLGTab*` template icons, and the six `CatLG*` player icons from `732:1511`), the opaque `1024×1024` 24-bit RGB `AppIcon.appiconset` (`721:1457`), and the floating `CatGlassTabBar` (`Vanmo/Shared/Components/CatUIComponents.swift`), with warm cream Day Mode derivation (`#FAF7F2` / `#E5DEC9` / `#18181B`) and `Outline` subtitle weight support (`SubtitleStyle.SubtitleOutlineWeight`). `CatGlassTabBar` (`726:1455` / `726:1513`, `68pt` height) and shared Liquid Glass surfaces use `View.catLiquidGlass` (`.glassEffect(...)` on iOS 26+ with `.ultraThinMaterial` fallback on iOS 17–25), a sliding `matchedGeometryEffect` active pill with `10×9` `CatPawDot`, and `CatBottomBarScrim` (`114pt`, 0→0.55 gradient). Home (`LibraryView` + `ContinueWatchingHeroPager`) follows Figma frames `21 · Home — Continue Watching Poster (Idle)` (`881:1502`), `22 · Home — Continue Watching Inline Loading (Silent)` (`881:1599`), `23 · Home — Continue Watching Inline Playing (Blur + Fit)` (`881:1697`), `24a · Home — Empty History (Module Hidden)` (`881:1810`), and `24b · Home — Last Page Elastic Pull to All History` (`881:1890`), removing the legacy top Hero card and server status pill while presenting an edge-to-edge portrait Continue Watching pager (up to 5 pages, over half screen height, hidden when watch history is empty) with 1.5-second dwell muted inline playback over a blurred portrait-poster backdrop, continuous scroll parallax, `MediaTitleLogoView` title logo support, below-header top-left Mute / top-right Fullscreen controls + fixed-position read-only progress bar (with no center play/pause button or perimeter loading glow), tap-to-detail routing, elastic last-page pull to `LibraryContinueWatchingListView`, immediate stop on any user scroll/pan gesture, synchronous `willResignActive` + `startsAutomaticallyFromInline = false` PiP suppression (while keeping `VPlayer.systemVideoLayer` mounted for Dolby Vision passthrough), and seamless single-engine handoff into full-screen `PlayerView`. `PlayerView`, `PlayerProgressBar`, `PlayerTracksPopover`, and `AirPlayRouteButton` (`Vanmo/Features/Player/Views/`) follow Figma `17 · Liquid Glass Player — Scrubbing Preview (852×393)` (`732:1536`) and `18 · Liquid Glass Player — Popover & HUD (852×393)` (`732:1631`), forcing `.environment(\.colorScheme, .dark)` over cinema surfaces, separating the bottom deck into a floating `PlayerProgressBar` (`20×20` lens bead thumb + `144×82` scrubbing preview card) and split transport/quick-action liquid glass islands, rendering brightness/volume gestures via `42pt` `VerticalGestureHUD` side capsules, and consolidating track/quality/speed controls in the `272pt` `ViewThatFits` `PlayerTracksPopover`. `MediaDetailView` follows Figma frames `19 · Movie Detail — Above the Fold` (`745:1621`) and `20 · Movie Detail — Full Parallax Scroll` (`745:1783`) using a continuous parallax hero (backdrop-first with 5-second multi-backdrop carousel and poster fallback), floating Liquid Glass back and `...` More actions, circular favorite/download controls, episode watched/in-progress states, cast roles, preserved collections, and `MEDIA SPECIFICATIONS` chips; shared `MediaTitleLogoView` exposes an optional `titleColor` parameter for Day/Night text parity while keeping macOS defaults intact.
- For the macOS "Black Cat Redesign" (Figma `O75W1XT1Q0btSrepDwEx39`, node `144:2`, including all 7 main app surfaces and 5 Preferences tabs `173:1151`, `182:1121`, `185:1143`, `186:1177`, `189:1196`, plus `1024×1024` Mac App Store icon `174:1101`), `VanmoMac/` uses the dual-theme `MacDesignTokens` / `MacThemeColors` (`VanmoMac/UI/DesignSystem/MacDesignTokens.swift`) supporting Night Mode (`#121316` / `#0B0C0E` + `#FFB547`), Day Mode (`#FAF7F2` / `#E5DEC9` / `#18181B` / `#B86A08`), and Follow System (synchronized with `NSWindow.appearance` and `preferredColorScheme`), plus constant dark `MacDesignTokens.Cinema` surfaces for the cinema player. Reusable components live in `VanmoMac/UI/Components/MacCatUIComponents.swift`, and 47 new `Mac*.imageset` SVG vectors (30 core UI/cat assets plus 17 `MacPref*` Preferences icons/illustrations; 50 `Mac*.imageset` SVGs total in the catalog alongside 23 `MacConn*` PNGs), `MacSubtitlePreviewScene`, and the regenerated `AppIcon.appiconset` live in `VanmoMac/Resources/Assets.xcassets/`. `MacSettingsWindowView` uses `MacSettingsWindowAccessor` (`.fullSizeContentView`, transparent hidden titlebar, `toolbar = nil`, `.ignoresSafeArea(.all, edges: .top)`) and custom `MacCatAmberToggleStyle` for a fully immersive `720×540` 5-tab preferences window, including `SubtitleOutlineWeight` (`None / Light / Medium / Heavy`) controls with live outline preview. The macOS player exposes quality selection in the `300px` floating glass drawer (`MacPlayerTrackDrawer`: `Audio | Subtitles | Quality | Episodes`) plus a `Quality` header pill, a floating `Skip Intro` capsule (`S` shortcut), a bottom-deck chapters/intro-mark popover (`list.bullet`), Prev/Next Episode controls (`[` / `]` shortcuts), an `AVRoutePickerView` AirPlay route picker, a bottom-deck PiP toggle alongside `P` and `⇧⌘P`, `MacPlayerTimelineState` 10Hz tick isolation, and 60fps loading perimeter/arc animations (respecting `accessibilityReduceMotion`); the `540×600` centered connection modal retains all 22 protocols with dynamic forms plus a Direct URL jump, `MacLibraryHomeView` removes the legacy Featured Hero Banner and lower Continue Watching row in favor of an edge-to-edge immersive `MacContinueWatchingHeroPager` (up to 5 pages, hidden when watch history is empty, with `MediaTitleLogoView`, page indicator dots + hover prev/next arrows, muted 1.5s dwell inline playback via `MacHomeInlinePreviewController` with zero-PiP isolation, immediate stop on scroll/window deactivation/route switch, and single-engine promotion to `MacPlayerWindowController`), `MacMediaDetailView` adds a 5-second multi-backdrop carousel, capability badges, episode watched/in-progress badges (`MacSleepingCatWatchedPill` / `MacCatProgressTrack`), `MEDIA SPECIFICATIONS` chips, and Share alongside `More` menu watched toggles and collections, `MacSearchResultsView` surfaces persisted recent searches (`search.recentQueries`) with single-entry removal and clear-all, `MacFavoritesListView` and `MacCollectionFolderListView` expose `4K` and `Unwatched` filter pills, and downloads stay in the standalone window styled with the Black Cat glass theme and disk storage bar.

## Design Guidance

Before designing, building, reviewing, fixing, or restyling UI:

1. Read [`.cursor/skills/ui-ux-pro-max/SKILL.md`](../.cursor/skills/ui-ux-pro-max/SKILL.md) and follow [`design-docs/ui-design-standards.md`](design-docs/ui-design-standards.md).
2. Run the skill's `--design-system` search from the repository root. Use `--stack swiftui` only for a follow-up implementation search. Do not use the skill's `html-tailwind` default, and do not persist a generated master file.
3. Apply the general rules in that design document: system controls, consistent SF Symbols, visible interaction states without layout shift, readable light and dark appearances, and the five-state model below.
4. Let the platform Figma frame and existing tokens override any palette, font, or icon recommendation from the search.

## Platform Separation

- iOS UI, navigation, full-screen player presentation, UIKit bridges, and device lifecycle behavior belong in `Vanmo/`.
- macOS UI, sidebar routing, AppKit windows, native settings, menu commands, keyboard behavior, and player-window lifecycle belong in `VanmoMac/`.
- `VanmoCore` must not import SwiftUI, UIKit, or AppKit.
- Share a SwiftUI component only when both apps need the same platform-neutral behavior. Do not force shared navigation or player presentation to remove superficial duplication.
- Only the shared views explicitly listed in `project.yml` are compiled directly into the macOS target.

## Localization

- User-visible chrome, buttons, empty states, alerts, and section titles go through `L10n.tr` in `VanmoCore`.
- Chinese is the source language. English lives in the shared catalog and table.
- Keep brand and protocol names (Vanmo, iCloud, CloudKit, Google Drive, SMB, Emby, Plex, and similar) in their original form.
- Do not translate server-provided media titles, cast names, or `error.localizedDescription`.
- Duration and season/episode labels use `LocalizedFormat`, not mixed `h`/`m` or `S01E01` chrome in Chinese.
- Changing the Appearance language setting does not require a live UI refresh; the next launch applies it.

## SwiftUI Expectations

- Keep View bodies small and move orchestration into the existing ViewModel or Store boundary.
- UI-observable coordinators remain on `@MainActor`.
- Use the narrowest appropriate state ownership and avoid parallel sources of truth for visible state.
- Provide previews for reusable and screen-level views, including representative states when practical.
- Use SF Symbols or approved project/Figma assets consistently; do not invent substitute iconography.
- Preserve cancellation, stale-result rejection, and cleanup behavior across navigation and lifecycle changes.

## Required Five-State Model

Every network-backed, persisted, or long-running screen must deliberately handle these five user-facing states:

1. **Empty:** No content exists or the user has not configured a source; explain the next useful action.
2. **Loading:** Work is active; preserve layout where practical and avoid indefinite unexplained spinners.
3. **Success:** Content or completion is visible and reflects the authoritative state owner.
4. **Error:** Explain the failure without exposing secrets and preserve recoverable user context.
5. **Retry:** Offer an explicit, idempotent recovery action when retry is safe; prevent duplicate requests or queue entries.

Features with richer state machines, such as downloads and playback, may add domain states but must still cover the equivalent empty, loading, success, error, and recovery experiences.

## Interaction and Accessibility

- Support Dynamic Type without clipping essential labels or controls.
- Provide meaningful accessibility labels, values, hints, and traits for icon-only controls, progress, toggles, and custom rows.
- Keep touch targets appropriate on iOS and pointer/keyboard focus behavior appropriate on macOS.
- Preserve visible focus, logical reading order, sufficient contrast, and Reduce Motion behavior for non-essential animation. The detail-page download hero is non-essential motion: Reduce Motion skips the flight and immediately shows Compact, the notch status bar, the fallback bar, or the macOS download icon. Island appear (`hidden → compact` only, critically damped), Compact→Expanded morph (one pure-black blob, system-island spring), Expanded→Compact collapse (critically damped so the blob cannot dip below the hardware island), completion, delete, and background/foreground handoff are also non-essential: Reduce Motion shows or hides the correct mode immediately. Delete and completion collapse the blob toward the hardware island with a critically damped spring so the island cannot overshoot and bounce. The hero capsule lands top-aligned to the hardware island, then grows to Compact without a settle bounce. ActivityKit is requested in the foreground alongside the in-app overlay. A 2026-09-17 operator walk confirmed Compact/Expanded hits still reach the fake island, and requesting in the foreground lets the scene absorb into the hardware island while the system Live Activity remains. Backgrounding a presentable download hides the in-app overlay immediately on resign-active and unhides the status bar. Returning keeps the activity and restores Compact with `playAppear` (Reduce Motion shows Compact immediately). Expanded content sits below the hardware island. Expanded dismisses on a press outside the blob, not a click. In-app Compact/Expanded follow LibraryHome `569:38`, `572:14`, and `570:259` with a pure-black shell. Notch phones without an island hide the system status bar. The hero shrinks to the leading slot while it flies, then a solid-blue capsule with a white icon and a white progress border appears in the key-window overlay (no video title or poster, no Expanded). Delete and completion scale that capsule away. The system location/microphone/hotspot privacy pill is not a third-party API. Island phones also hide the system status bar. A 2026-09-17 operator recording `tem/cmp.mp4` on iPhone 13 mini passed the shrinking flight, the landed blue capsule, lock-screen Live Activity, and pause-control sync.
- Do not encode status by color alone.
- Use concise, actionable error and retry copy.
- On macOS, verify expected keyboard shortcuts, window activation, and single-window behavior where specified.

## Accessibility Identifiers

- Give critical iOS controls stable, semantic accessibility identifiers when they are part of a repeatable interaction or golden journey. Prefer identifiers because visible labels can change with copy or localization.
- Use an exact accessibility label only as a fallback when no stable identifier exists. Labels must remain meaningful to users and assistive technologies; do not distort user-facing accessibility text solely for capture convenience.
- Keep identifiers unique within the active screen and tied to the control's purpose rather than its position or visual implementation.

## Verification Expectations

### iOS

- Build or run with `./run_device.sh` or `./run_device.sh --simulator` as required by the behavior.
- Physical-device UI evidence is screenshots plus a screen recording of the journey. Do not use a UI-test bundle or automated UI driver.
- Simulator UI evidence is an agent-operated walk: launch with `./run_device.sh --simulator`, interact in the Simulator, and capture `simctl` screenshots or recordings.
- Verify compact and relevant regular-width layouts, navigation stacks, full-screen player presentation, lifecycle transitions, and accessibility behavior.
- Device-only behavior must be verified on a device; collect diagnostics from local console logs.

### macOS

- Build or run with `./run_device.sh --macos`.
- Verify sidebar routing, detail overlays, independent player and downloads windows, window activation, keyboard commands, pointer interactions, and cleanup on close.

### Evidence Boundary

`VanmoCore` tests do not verify UI. A successful build does not verify the five states, Figma fidelity, accessibility, window behavior, or a golden journey. Record what was actually inspected and on which platform.

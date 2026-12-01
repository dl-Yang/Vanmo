# iOS Bug Fix Batch (2026-11-19)

**Status:** In progress  
**Status detail:** fixes 2-5 landed, physical-device acceptance pending; fix 1 root-caused in KSPlayer 2.3.4, fix deferred by user decision  
**Created:** 2026-11-19  
**Plan type:** Bug fix, followed by physical-device acceptance  
**Related reliability authority:** [`../../RELIABILITY.md`](../../RELIABILITY.md)

## Objective

Fix five user-reported iOS defects:

1. Entering the player for a 4K Emby movie crashes the app.
2. Player function buttons (PiP, AirPlay, Tracks, playback speed, Skip Intro) do not respond to taps.
3. Returning from a Settings subpage to the Settings root does not bring back the floating tab bar.
4. Pulling to refresh on Home marks the Emby server connection as failed; Home pull-to-refresh is removed.
5. Tapping the Home search capsule does nothing, and Search-tab results arrive slowly.

## Scope

- `Vanmo/Features/Player/Views/PlayerView.swift`: Liquid Glass hit testing on player chrome.
- `Vanmo/App/ContentView.swift`, `Vanmo/App/AppState.swift`: tab bar visibility reset and Home-to-Search focus request.
- `Vanmo/Features/Library/Views/LibraryView.swift`: remove `.refreshable`, wire the search capsule (`LibraryViewModel.refreshEmbyHome` doc comment updated to its remaining caller).
- `Vanmo/Features/Search/Views/SearchView.swift`, `Vanmo/Features/Search/ViewModels/SearchViewModel.swift`: search focus and search latency.

Out of scope: the TV-show season picker (user confirmed already fixed), macOS (`MacSearchViewModel` shares the old batch-publish search shape), the Emby search `Fields` payload, and cancellation handling inside `LibraryViewModel.refreshEmbyAndPersist`.

## Root Causes and Changes

1. **4K crash: not fixed, blocked on evidence.** The only crash log (`crash/crashlog.crash`, TestFlight build 4, 2026-09-14) aborts in KSPlayer `AudioEnginePlayer.prepare` → `AVAudioEngine.connect` (`AUInterfaceBaseV3::SetFormat` NSException), the multichannel failure of KSPlayer's default audio output. That signature is already addressed by commit `21bf34b` (2026-09-21): `VanmoApp.init` calls `MediaProbeBootstrap.configure()`, which sets the process-wide `KSOptions.audioPlayerType` to `AudioRendererPlayer` before any probe, thumbnail, or playback `KSMEPlayer` exists, and `KSPlayerEngine.loadPlayer` sets it again per load. A defensive `KSPlayerEngine` edit was drafted and reverted after review because it did not change current behavior.
   - 2026-11-20 device evidence: the current-build crash is `Fatal error: Not enough bits to represent the passed value` on the KSPlayer video decode thread at `FFmpegDecode.decodeFrame` (`FFmpegDecode.swift:109`, KSPlayer 2.3.4), right after `[Debug][PlaybackPerf] event=ready ... engine=ks hardware=true`. That block converts per-frame HDR10 mastering display metadata with trapping initializers (`UInt16(primaries.num)`, `UInt32(luminance.num)`, `UInt16(MaxCLL)`) and ignores the rational denominator. Bitstream SEI and MP4 `mdcv` values are raw 16-bit and always fit; Matroska `MasteringMetadata` floats are converted by FFmpeg as `lrint(value * 50000)`, so a malformed file that stores raw ST 2086 integers (or negative values) produces numerators far beyond `UInt16`, and Swift traps. SDR files and well-formed HDR10 files never hit it.
   - No app-side workaround exists: `FFmpegAssetTrack.codecpar` is internal to KSPlayer and FFmpeg has no option to drop this side data. Upstream 2.x ends at 2.3.4 without a fix; upstream 5.x ships a binary xcframework with `unsafeFlags`. The fix is a small KSPlayer patch (checked conversions that drop invalid metadata), delivered either as a vendored local package or a fork. The user deferred the fix on 2026-11-20.
2. **Unresponsive player buttons.** Exactly the five controls passing `catLiquidGlass(..., interactive: true)` failed; the transport and close buttons without it worked. Change: the five call sites drop `interactive: true`; the glass appearance is unchanged. Media Detail still uses interactive glass (`detailLiquidGlass`) and was not reported broken, so the failure appears specific to the player's landscape `UIHostingController` host; device acceptance should confirm Media Detail back/More still respond.
3. **Tab bar stays hidden.** Visibility is driven by `CatTabBarHiddenPreferenceKey` (OR reduction). After a Settings subpage pops, the preference is not re-emitted as `false`. Change: `ContentView` resets `isTabBarHidden` when `appState.settingsPath` becomes empty.
4. **Home pull-to-refresh.** Removed the `.refreshable` modifier from the Home `ScrollView`. Manual refresh remains available through the server status pill, which calls the same `refreshEmbyHome`.
5. **Home search and Search latency.**
   - The Home capsule calls `AppState.focusSearch()`, which sets `pendingSearchFocus` and switches to the Search tab with animation. `SearchView` consumes the flag with `onChange(initial: true)` (the tab content is created lazily on first selection) and focuses the field after the tab transition.
   - `SearchViewModel` publishes local library results immediately and merges each remote source as it finishes, instead of waiting for every source.
   - A `SearchServicePool` actor caches one connected service per connection snapshot. Previously every debounced query ran `connect` + `disconnect` per source; for Emby/Jellyfin that is a full `AuthenticateByName` round trip per keystroke. Only a failure on a reused session reconnects once (a fresh connect failure is not retried, so offline servers or wrong passwords do not double the cost); changed or removed connections are dropped and disconnected.
   - Pooled services such as `SMBService` are not thread-safe, so a new query awaits the previous (cancelled) search task before its remote phase; local results are still published first.
   - The Home capsule's tab switch animation honors Reduce Motion, matching `CatGlassTabBar`.
   - Not changed: the Emby search `Fields` list. `MediaDetailView` seeds its baseline content (overview, genres, cast, director) from the search item, so trimming fields would blank the detail page until metadata refresh succeeds.

## Verification

| Check | Result |
|---|---|
| `./scripts/check-app-build.sh ios-simulator` | 2026-11-19 pass after review fixes (`build/app-build-evidence/runs/20261119-172516-74527`); no warnings or errors in changed files |
| `./scripts/check-harness-docs.sh` | 2026-11-19 pass (0 failures) |
| Physical device: current-build crash log for the 4K Emby movie | 2026-11-20 collected; root cause in KSPlayer `FFmpegDecode.swift:109`; fix deferred |
| Physical device: PiP, AirPlay, Tracks, speed, Skip Intro respond; Media Detail back/More still respond | Pending |
| Physical device: Settings subpage → back shows the tab bar (also spot-check Library detail → back) | Pending |
| Physical device: Home has no pull-to-refresh; status pill refresh still works | Pending |
| Physical device: Home search capsule opens Search with keyboard focus | Pending |
| Physical device: Search shows local results first; repeated queries do not re-authenticate | Pending |

Device evidence to copy from Console: `[Debug][Player] event=ksCreate`, KSPlayer `[audio] audio type:`, the last `[Debug][Player]` / `[Debug][PlaybackPerf]` lines before the crash, `[Debug][TabBar]`, `[Debug][Home] searchTap`, `[Debug][Search] focusRequest consumed`. For the 4K crash, also collect the crash report from Xcode Devices (View Device Logs) or Settings > Privacy & Security > Analytics Data; a `JetsamEvent` report instead of a crash report means memory termination.

## Risks

- Until KSPlayer is patched, any HDR file with out-of-range mastering display or content light metadata (typically a malformed MKV) crashes on the first decoded video frame.
- The five player controls use `.buttonStyle(.plain)`; without interactive glass they have no press feedback at all.
- Pooled search services stay connected for the app lifetime (the Search tab view model is resident); an SMB or WebDAV session that expires server-side costs one failed request plus a reconnect.
- Incremental publishing shows only local results briefly when a new query starts, so remote sections can visibly reappear.
- The tab bar reset covers the Settings stack only; other tabs rely on the same preference and were not reported broken.
- `LibraryViewModel.refreshEmbyAndPersist` still records `CancellationError` as a server connection error; the status pill path uses an unstructured task and is not cancelled by gestures.

## Progress Log

- 2026-11-19: Implemented fixes 2-5; post-task review findings applied (search task serialization, retry only on reused sessions, Reduce Motion, stale doc comment). Reverted the drafted `KSPlayerEngine` change after confirming `21bf34b` already sets `AudioRendererPlayer` process-wide. iOS simulator Debug build passed. Awaiting physical-device acceptance and a current 4K crash log.

- 2026-11-20: User supplied the current-build crash; root-caused to KSPlayer 2.3.4 HDR metadata integer conversion. Patch approach (vendored package vs fork) presented; user deferred the fix.

## Next Step

User runs `./run_device.sh` on a physical iPhone, walks the device checks above, reproduces the 4K crash, and returns the crash/Jetsam report plus the listed Console lines. After acceptance, remove noisy temporary `[Debug]` logs and move this plan to `../completed/` (or split fix 1 into its own plan if it needs separate work).

## Open Decisions

- How to patch KSPlayer 2.3.4 (vendored `Packages/KSPlayer` local package vs a GitHub fork), and when. Either option changes `project.yml` for both iOS and macOS and needs an `ARCHITECTURE.md` / `docs/SECURITY.md` dependency note; KSPlayer 2.x is GPL-3.0.

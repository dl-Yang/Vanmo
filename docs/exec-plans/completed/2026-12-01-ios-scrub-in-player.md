# iOS Scrub Seeks the Playing Picture

**Status:** Completed  
**Created:** 2026-12-01

## Objective

Dragging the iOS progress bar, or swiping horizontally on the video, seeks the playing engine and moves the progress bar and time label with the finger. The frame at that position appears in the player surface. No second preview request and no thumbnail card.

## Scope

- iOS `PlayerViewModel` scrub gestures and `PlayerView` chrome.
- Remove iOS `ScrubPreviewLane` so a scrub cannot open another demuxer on the shared prefetch proxy.
- Update `docs/product-specs/ios-player-controls.md` to match.

## Out of Scope

- macOS hover/drag thumbnail card (`MacScrubPreviewLane`).
- Prefetch `maxConcurrentBodies`.
- Figma frame `732:1536`. The product decision replaces that card with the playing picture.

## Behavior

- While the finger is down, pause if playback was playing or buffering, update `seekTime` immediately, and coalesce `engine.seek` on the same player.
- The progress fraction and the current-time label follow the finger before the seek completes.
- On release, seek to the final time, report progress once, and resume only if playback was playing or buffering when the gesture began.
- A scrub does not register a second prefetch session and does not open `ScrubPreviewSession`.

## Verification

- `./scripts/check-harness-docs.sh`
- iOS Debug compile via `./scripts/check-app-build.sh ios-simulator`
- Device or simulator walk: open an Emby original VPlayer item through the localhost prefetch proxy. The log must show `engine.load() succeeded` on the proxy URL, with no `transcode open failed` / `fallbackDirect` for that open. Then drag the bar and swipe horizontally; the picture seeks, the bar and time follow, no preview card, and the log has no `previewLaneOpen`.

## Risks

- A fast drag still serializes real seeks, so the picture can lag the finger until the latest seek finishes.
- Emby/Jellyfin transcode reopen still happens on release when the existing `shouldReopenTranscode` rule matches, not on every drag sample.
- macOS still opens a second preview session while hovering or dragging its timeline.
- Localhost opens disable HTTP keep-alive. The 2026-12-02 iPhone walk opened the Emby original through the prefetch proxy without falling back to the direct URL.

## Progress

- **2026-12-01:** Plan opened. iOS scrub now seeks the playing engine, the thumbnail card is removed, and `ScrubPreviewLane.swift` is deleted. `./scripts/check-harness-docs.sh` passed. `./scripts/check-app-build.sh ios-simulator` passed (`build/app-build-evidence/runs/20261201-172938-30458`, xcodebuild exit 0) after review fixes for a second drag during commit, stale seek time, paused transcode recovery, and progress reporting. A device or simulator scrub walk is still open, so this plan stays in progress.
- **2026-12-02:** Device log on iPhone 17 Pro for Emby `Videos/205517` showed the proxy open succeed (`engine.load() succeeded`, first frame 7163 ms, no `fallbackDirect` or `previewLaneOpen`). A progress drag and a horizontal swipe each resumed playback. After the finger lifted, a seek that had already been issued for the final time was followed by another full seek before `play()`. Release now skips that extra engine seek when the last issued target is already within 0.25 s.
- **2026-12-02:** The operator accepted the rebuilt iPhone walk. Dragging the progress bar and swiping horizontally seek the playing picture, the bar and time follow the finger, and no thumbnail card appears. The shorter release after lift is accepted. An in-flight `performAccurateSeek` still cannot be cancelled, so a fast drag can lag until that seek finishes.
- **2026-12-01:** An Emby original open (`Videos/205517`, HEVC, about 6.7 GB) failed on the prefetch proxy with `VPlayerError` NSError code 0 (`openFailed`; `failure category=source`) and fell back to the direct Emby URL, which then opened. The proxy answers every response with `Connection: close`, while localhost opens used `persistentConnection: true` and `ReconnectPolicy.disabled`. Matroska probe seeks during open, the keep-alive request hit the closed socket, and FFmpeg reported `openFailed` before duration was known. iOS and macOS localhost opens now set `persistentConnection: false` and a bounded reconnect (2 retries, 1 s, because FFmpeg stores the delay as whole seconds). The macOS scrub-preview session uses the same proxy settings. Failure logs print `String(describing: error)`. The device walk above is still required; the pasted log matches the previous binary (`localizedDescription` only).

## Open Decisions

- None. Resume-after-scrub follows whether playback was playing or buffering at gesture start.

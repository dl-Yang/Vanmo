# Migrate Playback, Probe, Thumbnail, and Scrubbing from KSPlayer to VPlayer

**Status:** In progress  
**Created:** 2026-12-01  
**Related:** [`../../design-docs/dependency-license-audit.md`](../../design-docs/dependency-license-audit.md), [`2026-11-30-iso-disc-and-hls-boundary.md`](2026-11-30-iso-disc-and-hls-boundary.md)

## Objective

Replace `KSPlayer` and all legacy/GPL FFmpeg dependencies (`FFmpegKit`, `libsmbclient`, `Vanmo/Frameworks/FFmpeg`) across both iOS (`Vanmo`) and macOS (`Vanmo-macOS`) with the Apache-2.0 / LGPL `VPlayer` binary XCFramework SDK (`/Users/yingu/vplayer/Distribution`), eliminating GPL-3.0 copyleft contamination while preserving or upgrading host playback capabilities.

## Scope & Confirmed Boundaries

- **Platforms:** iOS (Simulator verification in this phase; physical device deferred to operator) and macOS.
- **Dependencies:**
  - Remove `KSPlayer` from `project.yml` and remove `Vanmo/Frameworks/FFmpeg`.
  - Add local `VPlayerBinary` (`/Users/yingu/vplayer/Distribution`) providing `VPlayer` (Swift XCFrameworks + LGPL dynamic FFmpeg frameworks).
  - Remove KSPlayer/libsmbclient-specific global locks and reflection hacks (`LibavformatOpenGate`, `LibavformatProtocolClose`, `LibavformatGateHold`, `KSMEPlayer+ProtocolClose`).
- **Host re-implementation using VPlayer:**
  - iOS & macOS playback engines (`VPlayerEngine`, `MacVPlayerEngine`) mounting `videoLayer` (`CAMetalLayer`) + `pictureInPictureLayer` / `systemVideoLayer` (`AVSampleBufferDisplayLayer`) for PiP and Apple system Dolby Vision dynamic RPU passthrough.
  - iOS & macOS subtitle overlay rendering driven by `VPlayer.subtitles(at:)` (`SubtitleEvent` rich runs, placement, bitmaps) and `subtitleFonts` registration.
  - iOS `smb://` routing unified onto `PrefetchProxy` (`SMBPrefetchByteSource` backed by MIT `SMBClient`) instead of `libsmbclient`.
  - Media probe & thumbnail extraction (`VPlayerMediaProbeProvider`, `VPlayerVideoThumbnailExtractor`) with `ByteSource` adapter for `smb://`, `ftp://`, `sftp://`, and `NetworkConfiguration` headers for HTTP(S).
  - macOS scrubbing preview (`MacScrubPreviewLane`) using `VPlayer.ScrubPreviewSession`. iOS scrubs seek the playing engine instead of opening a second preview session (`../completed/2026-12-01-ios-scrub-in-player.md`).
  - Unencrypted local BDMV / `.mpls` playback via `VPlayer.open(segments:)`.
- **Confirmed VPlayer Boundaries:**
  - `.iso` disc images: show explicit unsupported notice on both iOS and macOS (pure-Swift UDF reader remains deferred in [`2026-11-30-iso-disc-and-hls-boundary.md`](2026-11-30-iso-disc-and-hls-boundary.md)).
  - IPTV non-HTTP streams (`rtsp://`, `rtmp://`, `udp://`, `rtp://`), ASS `\p`/Bidi tags, and DVB/CEA-608-708 captions remain explicitly unsupported/degraded per VPlayer boundaries.

## Verification Plan

1. `swift test --package-path Packages/VanmoCore`
2. `./scripts/check-cloud-sync-multiplatform-scope.sh` and `./scripts/check-harness-docs.sh`
3. `./scripts/check-app-build.sh ios-simulator` and `./scripts/check-app-build.sh macos`
4. Binary license/symbol audit (`nm -gU` / `otool -L` / `strings`) verifying zero `_smbc_` and zero `--enable-gpl` symbols in built iOS Simulator and macOS products, and dynamic LGPL FFmpeg frameworks embedded.
5. Runtime regression walks on macOS (`./run_device.sh --macos`) and iOS Simulator (`./run_device.sh --simulator`) with `VanmoLogger` / `simctl` evidence.

## Progress Log

- 2026-12-01: Plan created; confirmed `.iso` unsupported messaging and VPlayer boundary acceptance with user.
- 2026-12-01: Removed `KSPlayer` from `project.yml`, deleted `Vanmo/Frameworks/FFmpeg` and legacy `LibavformatOpenGate`/`LibavformatProtocolClose`/`LibavformatGateHold` files, linked local `VPlayerBinary` (`/Users/yingu/vplayer/Distribution`), and regenerated `Vanmo.xcodeproj`.
- 2026-12-01: Implemented `RemoteRandomAccessReader` + `VPlayerByteSourceAdapter`, `VPlayerMediaProbeProvider`, `VPlayerVideoThumbnailExtractor`, `VPlayerSubtitleMapper` / `MacVPlayerSubtitleMapper`, `VPlayerEngine`, `MacVPlayerEngine`, `MacVPlayerView`, `ScrubPreviewLane` / `MacScrubPreviewLane` (`ScrubPreviewSession` hardware-first), unified `smb://` onto `PrefetchProxy` on iOS, enabled `dolbyVisionMode: .systemPassthrough`, and wired `.iso` unsupported error + local BDMV `open(segments:)`.
- 2026-12-01: Runtime verification caught and fixed two real integration bugs:
  1. iOS Simulator crash (`AVPictureInPictureController` null pointer) when `configuration.pictureInPicture` was enabled on a target where `AVPictureInPictureController.isPictureInPictureSupported() == false`; guarded `PictureInPictureConfiguration` with `AVPictureInPictureController.isPictureInPictureSupported()`.
  2. `CAMetalLayer.drawableSize` not synchronized to `bounds * scale` in `VPlayerSurfaceUIView` and `MacVPlayerSurfaceNSView`, which caused low-resolution full-bleed stretching; fixed to sync `drawableSize` on layout.
- 2026-12-01: Verified:
  - `./init.sh` (VanmoCore tests incl. `RemoteRandomAccessReaderTests`, CloudKit/multiplatform scope + architecture guards, Harness docs check): PASS.
  - `./scripts/check-app-build.sh all` (iOS Simulator + macOS Debug builds): PASS; both `Vanmo.app/Frameworks` and `Vanmo-macOS.app/Contents/Frameworks` embed the 14 VPlayer/LGPL FFmpeg frameworks + `libswiftCompatibilitySpan.dylib`, `0` `_smbc_` symbols, `--disable-gpl --disable-nonfree`, and `lgpl_gate.py binary` PASS (0 failures).
  - macOS runtime regression (`Vanmo-macOS.app` local MP4 + HTTP Range `PrefetchProxy` MKV+ASS, pause/resume/seek/close): `ready 117–198ms`, `firstFrame 198–262ms`, `seekEnd 30–40ms`, `26.00 fps`, `droppedDelta=0`, clean `Prefetch unregistered`.
  - iOS Simulator runtime regression (`iPhone 17 Pro`, MP4 + MKV + auto-loaded external `.ass` subtitle, pause/resume/seek/close): `ready 286–471ms`, `firstFrame 420–733ms`, `seekEnd 17–22ms`, `26.00 fps`, `droppedDelta=0`, `simctl` screenshot verified sharp 4:3 aspect-fit rendering and styled `"Red and italic"` subtitle overlay.

## Next Step

Await operator decision on physical iOS device regression (including hardware PiP, Dolby Vision system passthrough, and background audio).

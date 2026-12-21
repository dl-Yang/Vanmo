# Reliability

This document defines how Vanmo proves that the repository and user journeys are healthy, diagnosable, and restartable.

## Standard Paths

### Environment Requirements

- Swift and `xcodebuild` from the selected Xcode toolchain
- Python 3 for `scripts/check-harness-docs.sh`

### Bootstrap

OAuth credentials come from the git-ignored `Local.xcconfig` (template `Local.xcconfig.example`), which `Config/Secrets.xcconfig` includes into both app targets. A machine without it still builds and tests; those sign-in controls stay disabled, and unit tests never read real credentials. A Release or Archive build must have `Local.xcconfig`, or every OAuth sign-in ships disabled.

```bash
./init.sh
```

This resolves shared-package dependencies and then runs three baseline stages:

1. the `VanmoCore` suite
2. the CloudKit/multiplatform static scope check, including XcodeGen drift, target source whitelist, and VanmoCore UI-import guards
3. the Advanced Harness document, repository-local Markdown-link, and live narrative-consistency check

The third stage checks required files, repository-local Markdown links, the fast-baseline stage count, active/completed plan-index Status, product-spec/plan Status, and QUALITY current-baseline command paths. It does not build or launch either app.

After the three stages succeed, `./init.sh --full` adds Debug compile evidence for the iOS Simulator and macOS applications:

```bash
./init.sh --full
./scripts/check-app-build.sh ios-simulator
./scripts/check-app-build.sh macos
```

These commands compile only. They do not install, launch, test, or archive. Evidence is retained under `build/app-build-evidence/`.

#### Debug compile caches

`scripts/check-app-build.sh` uses isolated caches on purpose:

- DerivedData: `build/app-build-evidence/DerivedData/ios-simulator` or `.../macos`
- Swift package checkout: `build/app-build-evidence/SourcePackages`

Xcode's Incremental Build uses `~/Library/Developer/Xcode/DerivedData` and the IDE package cache. That path is usually already warm. The `check-app-build.sh` path often starts with Resolve Package Graph and remote package updates, so a first script run can sit on `Updating from …` for a long time before it compiles Vanmo sources.

An Xcode Incremental Build does not replace this script. The isolated caches exist so the recorded `.app` path, command line, and package checkout stay independent of the operator's IDE DerivedData.

`run_device.sh` is not an evidence script. It resolves Xcode's default `Vanmo-<hash>` DerivedData through `xcodebuild -showBuildSettings` and builds into it, so the IDE and the launch script keep one build and package cache. Do not run it while Xcode is building the same project, because both use the shared build database. Quit a running Vanmo-macOS before `./run_device.sh --macos`; otherwise `open` only activates the old process. `--clean` deletes the shared Vanmo DerivedData, including Xcode's copy. If the settings query itself fails, delete `~/Library/Developer/Xcode/DerivedData/Vanmo-*` manually.

Follow these two rules:

1. **Run script platforms one at a time.** `./scripts/check-app-build.sh all` already builds iOS Simulator then macOS in one process. Do not start `ios-simulator` and `macos` as two concurrent processes. The script refuses a second instance that would share `SourcePackages`. After the shared package cache has resolved once, a later serial script run can increment.
2. **Do not share the evidence package cache.** Keep Xcode on its default DerivedData. Do not point Xcode at `build/app-build-evidence/SourcePackages`. Do not start the script while another `check-app-build.sh` or an `xcodebuild` using that same `clonedSourcePackagesDirPath` is still running.

A second serial script run is faster than the first because the isolated package checkout already exists. It is still not the same cache as Xcode.

### Focused Verification

```bash
swift test --package-path Packages/VanmoCore
./scripts/check-cloud-sync-multiplatform-scope.sh
./scripts/check-architecture-guards.sh
./scripts/check-harness-docs.sh
./scripts/check-app-build.sh ios-simulator
./scripts/check-app-build.sh macos
./run_device.sh --simulator
swift test --package-path Packages/VanmoCore --filter DownloadTests
```

Use the smallest relevant check during iteration, then run the required broader check before claiming completion.

### Start or Build

```bash
./run_device.sh
./run_device.sh --simulator
./run_device.sh --macos
```

The default path targets an iOS device. Use `--simulator` for iOS Simulator and `--macos` for the native macOS app. Record the platform, configuration, and whether the command built, installed, launched, or only compiled.

### iOS Visual Verification

iOS UI evidence is visual. The repository has no UI-test target and ships no UI driver.

```bash
# Physical device: install and launch, then capture screenshots and a recording
./run_device.sh

# Simulator: the agent launches and operates the app
./run_device.sh --simulator
xcrun simctl io booted screenshot /tmp/vanmo-simulator.png
xcrun simctl io booted recordVideo /tmp/vanmo-simulator.mp4
```

Physical-device journeys require a connected and trusted iOS device plus valid signing. After `./run_device.sh` installs and launches Vanmo, the operator captures screenshots and a screen recording of the exact walk. Matching sanitized logs still come from Xcode Console or Console.app. Simulator frames do not replace device-only evidence.

Simulator journeys are agent-operated. The agent boots and launches Vanmo with `./run_device.sh --simulator`, interacts with the Simulator, and captures screenshots or recordings through `simctl io`. `simctl` launch or terminate alone does not prove a user journey.

For Simulator taps only, the agent can use Homebrew `idb` (`idb ui describe-all`, `idb ui tap`). `idb` is an external host tool, not a repository dependency, and must not drive physical-device evidence. In the landscape player as observed on iPhone 17 Pro, `describe-all` reports landscape frames, but `tap` takes portrait points: take the frame center, then tap at `x = portraitWidth - landscapeY`, `y = landscapeX` (`portraitWidth` is 402). Confirm the mapping on one known control first, because the other landscape orientation maps differently. Use `--duration 1.2` for a long press. Playing controls auto-hide after about 3 seconds, so pause or reveal the controls again before each tap.

Keep screenshots, recordings, and console excerpts free of secrets before sharing them. Retain visual evidence with the governing plan or review notes.

Current evidence as of September 17, 2026:

- The fast `./init.sh` baseline is three stages: `VanmoCore` tests, the CloudKit/multiplatform static check, and the Harness documentation check.
- Focused `./scripts/check-app-build.sh ios-simulator` remains the iOS Debug compile evidence command.
- iOS physical-device UI evidence is a screenshot and screen-recording walk.
- iOS Simulator UI evidence is an agent-operated walk with `simctl` captures.

### Debug

- Reproduce on the relevant device or Mac and inspect Xcode Console or Console.app.
- Use `VanmoLogger` for all debug and diagnostic logs. Do not add `print`, `NSLog`, or a raw `os.Logger`. Choose the matching category (`player`, `prefetch`, `network`, `library`, `metadata`, `subtitle`, or `storage`).
- Add narrowly scoped `#if DEBUG` local console logs only at critical entry points, state transitions, asynchronous boundaries, error branches, and return values.
- Use a stable searchable prefix such as `[Debug][Downloads]` or `[Debug][PlaybackPerf]`.
- Never add remote instrumentation, telemetry, log upload, or an external observation service for device debugging unless explicitly authorized.
- Redact credentials, tokens, cookies, complete authenticated URLs, private file contents, and sensitive path components before sharing logs.

### Playback Performance

Playback performance evidence uses local Debug `VanmoLogger` output and Instruments only. Filter Console for `[Debug][PlaybackPerf]` (Player or Prefetch category) to capture engine-ready timing, buffering duration, seek recovery, KS frame/A-V-sync/drop aggregates, prefetch response work, and iOS thermal-state changes. These logs contain source categories and aggregate values, not complete URLs or media titles.

Use the same media, source, network, device, and build for before-and-after comparisons. Record at least three cold starts plus one 15-minute steady run, two non-adjacent seeks, pause/resume, item switching, and close cleanup. iOS requires a physical-device Energy Log (Power Profiler on Xcode 26), Time Profiler, Network, and Allocations pass for heat claims; Simulator output is compile and functional evidence only.

On Xcode 26, `xctrace` has no Energy Log template; use `--template 'Power Profiler'` with `--instrument 'Time Profiler' --instrument 'Network Connections'`. Its battery reading stays at 0 %/hr while the device charges, so battery-drain claims need an unplugged run. Start Allocations with `--launch -- com.vanmo.app` and a time limit long enough to cover playback: on 2026-10-20 `--attach <pid>` failed for Allocations although Time Profiler attached to the same pid. Network Connections can miss app traffic while a `utun` tunnel is active; cross-check throughput against `PlaybackPerf` `bytesDelta`.

Debug A/B controls:

```bash
# Keep normal native-container routing unless explicitly comparing AVFoundation.
VANMO_NATIVE_VIDEO_ENGINE=av

# Compare localhost HTTP prefetch pipelines without changing the Release default.
VANMO_PREFETCH_PIPELINE_DEPTH=4 # or 8 / 16

# Repeatable lifecycle run: steps start 4 s apart after the first `playing` state.
VANMO_DEBUG_PLAYER_SCRIPT=seek:0.6,seek:0.2,pause,resume,wait:3,close

# Paused subtitle-track switches: `subtitle:<track-id|off>` selects a track; `log` records the track count and whether a cue is active.
VANMO_DEBUG_PLAYER_SCRIPT=pause,seek:0.5,wait:1,subtitle:0,log,subtitle:1,log
```

Pass `-playback.resumePlayback '<false/>'` as a launch argument so cold starts begin at 0. The string `NO` does not disable resume on macOS. iOS `VANMO_DEBUG_PLAY_FILE` accepts a Documents-relative path, and the iOS Files and macOS acceptance hooks accept `VANMO_DEBUG_OPEN_PATH` and `VANMO_DEBUG_PLAY_NAME`. KSPlayer and AVFoundation `firstFrame` use different signals and are not directly comparable. On an iOS device, pass these variables with `xcrun devicectl device process launch --device <id> --terminate-existing -e '<json>' com.vanmo.app`. On 2026-10-21, `idevicesyslog` captured no Vanmo lines from an app launched this way. Add `--console` and put `"OS_ACTIVITY_DT_MODE":"1"` in the JSON, then redirect the command's output to a file. With `--console`, the command blocks until the app exits. The 2026-10-12 matrix is recorded in [`exec-plans/completed/2026-09-21-playback-performance.md`](exec-plans/completed/2026-09-21-playback-performance.md).

The default native-container policy still prefers KSPlayer for MP4/MOV/M4V, and the default HTTP prefetch depth remains 16 until same-source device evidence supports a lower value. SMB, FTP, and SFTP byte sources use a single in-flight chunk because their source actors serialize reads.

## Debug and Release CloudKit Boundary

`CLOUDKIT_SYNC_ENABLED` and cloud entitlements are enabled for iOS and macOS Debug and Release. Personal-team fallback entitlement files still omit iCloud. Debug can verify local fallback when ModelContainer creation throws, and a signed Debug device or Mac can exercise real CloudKit.

A real CloudKit claim requires a signed physical iOS device or Mac, the Cloud entitlements, an iCloud account, the bound `iCloud.com.vanmo.app` container, a recorded user flow, and non-sensitive evidence. Do not infer it from `./init.sh`, a Simulator Debug launch, or the presence of synchronization code. A signed-device export that ends as `CKErrorDomain` code 2 with empty userInfo is not a schema failure by itself: `NSPersistentCloudKitContainer` strips nested partial errors, and a 2026-09-02 probe recorded `Quota exceeded` (`CKError` 25) for `iCloud.com.vanmo.app`.

## Golden Journeys

1. **Connect, scan, and find media**
   - Connect to a supported readable source, choose the intended scope, complete a scan or server synchronization, and find imported media in the library or search.
2. **Resolve, play, and persist progress**
   - Start a supported item, verify the appropriate player path, stop or close cleanly, and confirm progress restoration without exposing a credential-bearing URL.
3. **Download and recover**
   - Queue media from a real SMB or HTTP source, verify no duplicate tasks, pause and resume individual and global work, restart, continue from existing partial files, and navigate back to the correct detail.
4. **Platform navigation and lifecycle**
   - On iOS, verify tab navigation and full-screen player presentation. On macOS, verify sidebar routing, the independent player window, downloads window, and cleanup on close.
5. **Optional cloud synchronization**
   - On a signed device or Mac with an iCloud account and the bound container, verify only the intended connection, bookmark, favorite, and minimal playback state across devices; confirm credentials and the full media catalog are excluded.

Each journey must record the source type, platform, configuration, steps performed, outcome, and sanitized failure evidence.

## Evidence Boundaries

| Evidence | What it proves | What it does not prove |
| --- | --- | --- |
| `VanmoCore` tests | Shared model and infrastructure behavior covered by those tests | App UI, player rendering, platform lifecycle, or real remote services |
| Static scope check | Declared CloudKit and cross-platform boundaries satisfy the check | Runtime CloudKit synchronization or successful app compilation |
| Architecture structure guards | `project.yml` target sources and dependency direction stay inside the whitelist, committed `pbxproj`/schemes match a non-mutating XcodeGen generate after format normalization, and `VanmoCore` has no unconditional UIKit/AppKit/SwiftUI imports | App compilation, launch, or that a local Xcode `DEVELOPMENT_TEAM` rewrite is absent |
| Simulator `simctl` launch/terminate | The exact recorded simulator management command completed | Screenshots, recordings, or a golden journey |
| Agent-operated Simulator walk | The agent launched Vanmo and captured the recorded Simulator screenshots or recording | Physical-device hardware, signing, Figma fidelity, real-source flows, or product journeys 1–3 |
| Physical-device screenshot and recording | The exact recorded walk completed on that signed device, with retained frames | Other walks, complete UI coverage, Figma fidelity, accessibility quality, or an unfilmed step |
| Debug app compile check | The selected application target compiled for the recorded Debug configuration and destination | Installation, launch, UI behavior, physical-device signing, real-source flows, or real CloudKit transport |
| `check-app-build.sh` Debug compile | The selected target compiled in the isolated evidence DerivedData and SourcePackages | An Xcode Incremental Build, launch, or that iOS and macOS can share one DerivedData or run as two parallel processes |
| App build | A target compiled for the recorded configuration and environment | Launch quality or completion of a user journey |
| App launch | Startup reached the recorded state | End-to-end playback, downloads, synchronization, or recovery |
| Manual golden journey | The exact recorded flow worked in that environment | Other source types, platforms, accounts, or configurations |

## Reliability Rules

- A long-running operation must expose visible state, cancellation or pause semantics where supported, and a diagnosable failure path.
- Restart behavior is part of acceptance for persisted queues, security-scoped folders, playback progress, and caches.
- Cleanup must converge on one safe path for player windows, prefetch sessions, temporary files, and media-server reporting.
- Do not mark an unrun platform or environment as passing.
- Convert repeated failures into focused tests, static checks, or documented manual acceptance steps.

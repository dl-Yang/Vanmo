# Independent Player SDK — Capability Requirements and Priority Roadmap

**Status:** Proposed (capability requirements and priorities defined; implementation not started)  
**Decision area:** Playback engine replacement, standalone SDK scope, dependency licensing  
**Date:** 2026-11-20  
**Update trigger:** Any change to the SDK scope, priority order, licensing constraints, phase exit criteria, or host integration contract; any decision to adopt, defer, or cancel the SDK project  
**Related:** [`dependency-license-audit.md`](dependency-license-audit.md)

This document defines, at the capability level, what an independently developed player SDK must provide to replace the current GPL-licensed playback stack with an equal or better experience. The SDK will be built as a **separate project**, decoupled from the host applications; host apps integrate it through a thin adapter. Requirements below are derived from a functional audit of the host's current playback experience but are deliberately expressed **independently of any existing implementation**: they describe future functionality and priorities, not internal APIs or code structure of the current player or the host apps.

This is an engineering planning document, not legal advice. Licensing conclusions must be confirmed with qualified counsel before distribution.

## 1. Goals and Non-Goals

### Goals

- A standalone, reusable playback SDK for iOS and macOS that covers the host's full progressive local and network media corpus (excluding the non-goals below).
- Experience parity with the current playback stack as the baseline, with explicitly prioritized improvements beyond it.
- A licensing posture intended to be compatible with closed-source distribution and App Store review, subject to the relinking obligations in §2 and counsel confirmation: permissive SDK code, LGPL-only third-party backends, no GPL components in the shipped binary.
- A clean, host-agnostic integration contract so the SDK carries no knowledge of the host's connections, catalog, caching, or UI.

### Non-Goals (owned by the host or deferred)

- **HLS / adaptive streaming playback.** The host keeps its native adaptive-streaming path; the SDK targets progressive single-file media.
- **Blu-ray disc navigation and menus.** Disc-image playback stays experimental/deferred; the SDK may expose raw stream playback but owes no disc-navigation capability.
- **Remote protocol clients** (SMB, FTP, SFTP, WebDAV, cloud drives). The host owns these and feeds the SDK through a byte-source abstraction (see §4 and F7).
- **Online subtitle search, DLNA/casting, video AirPlay.** Host-side or native-path responsibilities.
- **Any player UI.** The SDK emits renderable data and a render surface; all presentation stays in the host.

## 2. Licensing and Development Discipline

These constraints shape every feature decision and are not negotiable within this project:

1. **SDK-owned code is Apache-2.0.** No GPL or LGPL code is copied into SDK sources.
2. **Backend is an LGPL build of FFmpeg** (LGPL-2.1-or-later), configured without GPL-only components and without GPL protocol libraries. Linking must satisfy LGPL relinking terms (dynamic frameworks, or static linking with relinkable object material). Distribution carries the FFmpeg source offer, build configuration, and attribution.
3. **No GPL protocol libraries inside the SDK.** Remote-protocol playback is achieved by the host supplying bytes (local proxy or byte-source interface), never by linking GPL client libraries into the SDK.
4. **Independent implementation.** The current GPL player may be used only as a black-box behavioral reference (run it, observe inputs/outputs). Reading its source while implementing the same functionality creates derivative-work risk and is prohibited for SDK contributors; if source-level study is ever required, it must go through a documented clean-room separation.
5. **Permissive third-party components are allowed** (e.g., ISC/BSD/Apache libraries for subtitle rendering or codec support), each with its attribution obligations tracked.
6. **Reproducibility.** All dependency versions are pinned; the exact source of any shipped build is recoverable from the SDK repository.

## 3. Capability Model

The SDK is organized into ten capability domains. Each domain is specified in §5 with priorities; §6 sequences them into phases.

| Domain | Responsibility |
|---|---|
| Playback core | Lifecycle, state machine, timing, seek, rate, buffering, shutdown |
| Format coverage | Containers, video/audio codecs, hardware/software decode policy |
| Video output | GPU rendering, color/HDR handling, geometry, frame access |
| Audio output | Rendering, clock, channel policy, resampling, output selection |
| Subtitles | Embedded and external subtitle decoding/parsing as queryable styled events |
| Tracks and metadata | Track enumeration/selection, chapters, stream descriptions |
| Input and network | Byte sources, HTTP behavior, headers, ranges, multi-instance isolation |
| Platform integration | Picture in Picture, background audio, interruptions, macOS parity |
| Tooling and diagnostics | Media probing, thumbnail extraction, runtime statistics |
| Robustness and safety | Graceful failure, malformed-input tolerance, resource bounds |

## 4. Host Integration Contract (macro)

The SDK exposes, per playback instance:

- **Observable state**: playback state, current time, duration, buffering progress, end/error events.
- **Async lifecycle**: prepare/open with a readiness signal, play/pause/stop, seek with a completion signal, and an **awaitable shutdown** that guarantees resource and connection release before the next open.
- **Track control**: enumerate and select audio/subtitle tracks; query chapters and stream descriptions.
- **Subtitle events**: time-indexed, styled subtitle events (rich text, bitmap, placement) that the host renders in its own UI.
- **Render surface and frame access**: a platform view, first-frame signal, current-frame capture, and paused frame stepping.
- **Statistics**: fps, dropped frames, audio/video sync drift, bitrate, bytes read — sufficient for performance regression comparison.
- **Per-instance configuration**: decode policy, buffer watermarks, audio output selection (including a silent output), probe behavior. No process-global mutable configuration.

The host owns: source URL resolution and credentials, remote protocols and caching/prefetching, engine selection between the SDK and native playback, all UI, Now Playing/remote commands, and AirPlay routing. The SDK must support **multiple concurrent instances** (main playback plus a muted preview instance) without shared-state interference, and must be cancellation-safe under structured concurrency.

## 5. Feature Requirements by Priority

Priority definitions:

- **P0 — Playable core.** Without it the SDK cannot replace the current stack for everyday use. Phase 1 scope.
- **P1 — Experience parity.** Required for a ship-quality replacement of the current experience. Phase 2 scope.
- **P2 — Differentiation.** Measurable improvements over the current experience. Phase 3 scope, individually schedulable.

### F1. Playback Core

| Priority | Capability |
|---|---|
| P0 | Asynchronous open/prepare with an explicit readiness signal; play/pause/stop; duration and current-time reporting |
| P0 | Accurate (frame-level) seek with a completion signal; correct frame display after a seek performed while paused |
| P0 | Resume from an arbitrary start position; playback rate change with pitch preservation; volume and mute |
| P0 | Buffering state with automatic resume according to the pre-buffering play state; distinct end-of-stream vs. error termination |
| P0 | Deterministic, awaitable shutdown: all demux/decode/network resources released before shutdown completes |
| P1 | Configurable buffer watermarks (forward target and maximum) tuned for network sources |
| P1 | Bounded, configurable probing so first frame is not delayed by full-stream analysis |
| P2 | Frame pacing with catch-up/drop policy under load; faster cold start; loop and gapless behaviors if the host needs them |

### F2. Format and Codec Coverage

| Priority | Capability |
|---|---|
| P0 | Containers: MP4/MOV/M4V, MKV, TS/M2TS, AVI, WebM, FLV, WMV/ASF, MPEG-PS/VOB, 3GP, RM/RMVB, OGV; audio-only files (FLAC, OGG, MP3, WAV, AAC, M4A) |
| P0 | Video decode: H.264, HEVC (8/10-bit), MPEG-4, MPEG-2, VP9; **hardware-first with per-stream automatic software fallback** (a decode failure must not force a full session reopen in software) |
| P0 | Audio decode: AAC, MP3, FLAC, Opus, Vorbis, PCM, AC3, EAC3, DTS core |
| P1 | AV1 (hardware where the chip supports it, software otherwise); TrueHD/MLP and DTS-HD with an explicit downmix/core policy; VC-1 and RealVideo for legacy corpora |
| P1 | Embedded subtitle codecs (text and bitmap) — see F5 |
| P2 | Coverage expansion driven by a field-failure corpus; explicit "unsupported" signaling instead of silent failure |
| Deferred | ISO/BDMV disc structures (experimental at most); HLS (host native path) |

### F3. Video Output

| Priority | Capability |
|---|---|
| P0 | GPU (Metal) render surface on iOS and macOS; correct color-space handling per stream; rotation, anamorphic aspect, and fit/fill/stretch geometry |
| P0 | First-frame signal (so the host knows when to remove cover art); current-frame capture; frame stepping while paused |
| P1 | HDR10/HLG output through the platform's extended-dynamic-range path with per-frame mastering/content-light metadata |
| P1 | Dolby Vision: detection, defined decode/display behavior for supported profiles, and an explicit, non-crashing degradation policy for unsupported ones |
| P1 | **Metadata robustness as a hard requirement**: out-of-range or malformed HDR metadata is validated and dropped, never converted with trapping arithmetic. Malformed files must degrade, not crash. |
| P2 | Tone-mapping quality options; display-capability-aware output; pacing improvements measurable in dropped-frame and sync-drift statistics |

### F4. Audio Output

| Priority | Capability |
|---|---|
| P0 | Low-latency audio rendering with the audio clock as playback master; resampling to the device format; stereo downmix |
| P0 | Per-instance audio output selection, including a **silent output** for preview instances; no process-global audio configuration |
| P0 | Background playback; recovery from interruptions and route changes |
| P1 | Channel policy: auto/stereo/surround modes; multichannel output when the current route supports it, capability-aware downmix otherwise; multichannel sources must never crash the render graph |
| P2 | Optional passthrough policy (explicit decision, not default); audio post-processing hooks if the host requests them |

### F5. Subtitles

| Priority | Capability |
|---|---|
| P1 | Embedded subtitle decoding: text tracks and bitmap tracks (PGS/VOBSUB) exposed as styled events with placement |
| P1 | External subtitle parsing: ASS/SSA, SRT, WebVTT; rich-text styling (font, color, outline, alignment) and screen placement preserved in the event model |
| P1 | Time-indexed subtitle query (the host polls by playback time); subtitle delay adjustment; embedded/external mutual exclusion; clean disable/clear semantics |
| P1 | Rendering stays host-side: the SDK emits data (attributed text, bitmaps, placement), never draws subtitles into the video surface |
| P2 | High-fidelity ASS features (positioning animations, karaoke, embedded fonts); encoding auto-detection for legacy subtitle files |

### F6. Tracks and Metadata

| Priority | Capability |
|---|---|
| P0 | Enumerate audio tracks with language/title; select the active audio track |
| P1 | Enumerate and select subtitle tracks; stream descriptions rich enough for UI display (codec, channel count, resolution); track language metadata |
| P1 | Chapters (title, start, end) from container metadata |
| P2 | Additional stream metadata (attachments, embedded cover art) if the host needs it |

### F7. Input and Network

| Priority | Capability |
|---|---|
| P0 | Local file input; HTTP(S) input with custom headers and byte-range reads; correct behavior behind a localhost caching proxy |
| P0 | Configurable probe/open behavior so the SDK does not issue duplicate upstream connections that a caching proxy would cancel |
| P1 | **Host-supplied byte-source interface**: the SDK can read from an abstract seekable byte source, letting the host implement SMB/FTP/SFTP/WebDAV/cloud playback without any protocol library inside the SDK |
| P1 | Multi-instance isolation (main + preview instance sharing one upstream session); cancellation-safe reads and teardown |
| P2 | Network resilience policies (bounded retry/reconnect), bandwidth hooks for host-side adaptation |

### F8. Platform Integration

| Priority | Capability |
|---|---|
| P1 | Picture in Picture built on a sample-buffer display layer, with full playback-state delegation (play/pause, time range, skip intervals, background-audio policy) and correct behavior across source switches and automatic PiP transitions |
| P1 | Audio-session policy for long-form video playback; macOS render/window parity with iOS behavior |
| P2 | Deeper lifecycle hardening (memory pressure, thermal-aware decode policy) informed by field statistics |

### F9. Tooling and Diagnostics

| Priority | Capability |
|---|---|
| P1 | **Lightweight media probe**: demux-level inspection (duration, streams, codecs, dimensions, dynamic range) without instantiating a full playback pipeline; timeout and cancellation support |
| P1 | Keyframe/thumbnail extraction: open muted, capture the first suitable frame, encode, close; bounded concurrency, timeout, cancellation |
| P1 | Runtime statistics: display fps, dropped frames/packets, audio/video sync drift, video bitrate, bytes read |
| P2 | Structured diagnostic event hooks and an A/B measurement harness for performance regression tracking |

### F10. Robustness and Safety

| Priority | Capability |
|---|---|
| P0 | Graceful, typed failure on unsupported or corrupt input; bounded memory growth; no crash on malformed metadata (see F3) |
| P1 | A robustness corpus (malformed containers, out-of-range HDR metadata, unusual channel layouts, truncated files) run in CI; memory-pressure and thermal behavior verified on device |
| P2 | Continuous corpus expansion from field reports; fuzzing of demux-facing paths |

## 6. Phased Roadmap

| Phase | Scope | Exit criteria |
|---|---|---|
| **1 — Playable core** | All P0 items (F1–F4, F6–F7, F10) | The SDK plays the P0 format corpus (F2) end-to-end on real iOS and macOS devices: open, resume, seek (including paused seek), rate, volume, buffering recovery, clean shutdown. Hardware-first decode with software fallback verified. No GPL components in the binary. |
| **2 — Experience parity** | All P1 items | HDR/Dolby Vision, subtitles (embedded + external, styled), track/chapter UI data, PiP, probe/thumbnail tooling, and statistics reach parity on a defined regression scenario set; performance baselines (§7) are no worse than the current stack on the same sources and devices. |
| **3 — Differentiation** | P2 items, individually scheduled | Measured, documented improvements: cold-start and seek latency, frame pacing/sync drift, robustness corpus pass rate, startup probe cost. Each improvement ships with before/after evidence. |

Phases are capability gates, not calendar commitments. Phase 2 items may start opportunistically during Phase 1, but the Phase 1 exit gate must pass before the SDK is considered a replacement candidate.

## 7. Acceptance and Quality Gates

- **Performance baselines** (measured on physical devices, same sources, A/B against the current stack): time-to-ready, time-to-first-frame, seek completion latency, rebuffering count/duration, audio/video sync drift, dropped-frame rate, thermal behavior during sustained high-bitrate playback.
- **Scenario regressions**: paused seek shows the new frame; PiP start/stop/restore across source switches; main + preview dual-instance playback over one shared upstream; background audio and route changes; resume-position accuracy; subtitle delay and track switching; probe/thumbnail extraction over remote byte sources.
- **Robustness corpus**: malformed HDR metadata files degrade without crashing; multichannel audio renders or downmixes without crashing; truncated/corrupt inputs fail with typed errors.
- **Compliance gates**: binary scan for known GPL components (e.g., smbclient symbols, GPL configure flags) plus a pinned dependency-license inventory; LGPL relinking material, FFmpeg source offer, and third-party attribution ship with every distribution; dependency versions pinned.
- **Evidence discipline**: package tests, builds, and device walks prove different things; parity claims require device-level evidence, not simulator or compile-only results.

## 8. Risks and Open Decisions

### Risks

- **Engineering scale.** A full playback pipeline (demux, decode, sync, Metal rendering, HDR, subtitles, PiP) is a multi-quarter effort for a small team; the phased gates exist to keep value deliverable incrementally.
- **HDR/Dolby Vision depth.** Correct EDR output and DV profile handling are the highest-risk parity items; degradation policies must be defined early.
- **ASS fidelity.** Styled subtitle parity has a long tail; a permissive rendering library (e.g., ISC-licensed) should be evaluated early in Phase 2.
- **PiP edge cases.** Sample-buffer-layer PiP across source switches and background transitions is historically defect-prone; it needs dedicated device testing.
- **LGPL backend ownership.** Building and maintaining the LGPL FFmpeg configuration (per platform, per release) is an ongoing cost the SDK project must own.
- **Fallback.** If Phase 1 slips materially, licensing a commercial LGPL player edition paired with an LGPL FFmpeg rebuild remains the cheaper interim remediation (the license audit notes the player swap alone is insufficient while GPL-configured FFmpeg binaries remain); the SDK project does not block that decision.

### Open Decisions

- SDK project name, repository location, and minimum platform versions.
- FFmpeg build ownership: vendored build scripts in the SDK repository vs. a dedicated build pipeline.
- Subtitle rendering approach for Phase 2 (permissive library vs. own parser).
- Whether iOS remote-protocol playback moves fully to host-supplied byte sources (which would also retire the current protocol-serialization machinery in the host).
- Counsel review of the licensing posture before any external distribution.

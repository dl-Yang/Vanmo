# ISO Disc Support, HLS Boundary, and Probe Network Header Routing

**Status:** Not started  
**Created:** 2026-11-30  
**Plan type:** Host-side planning for VPlayer migration boundaries (no code edits yet)  
**Related:** [`../../design-docs/dependency-license-audit.md`](../../design-docs/dependency-license-audit.md), [`../../design-docs/player-sdk-capability-roadmap.md`](../../design-docs/player-sdk-capability-roadmap.md)

## Objective

Define the host-side responsibilities and verification gates in Vanmo to close the remaining migration boundaries against KSPlayer without introducing GPL or `libbluray` dependencies:

1. **Unencrypted `.iso` disc images**: replace KSPlayer's experimental direct ISO attempt with a pure-Swift read-only UDF / ISO-9660 reader in `VanmoCore` feeding `VPlayer.open(segments:)`, or finalize explicit unsupported UX where encryption/menus are present.
2. **HLS `.m3u8` routing and fallback**: align `AVPlayerEngine` and VPlayer's explicit HLS playlist support (with `NetworkConfiguration` header/security forwarding) so non-AVPlayer-compatible HLS codecs and media-server transcode streams have a clear ownership boundary.
3. **Authenticated probe and thumbnail extraction**: wire `MediaProbeQueue` and `VideoThumbnailQueue` to pass `NetworkConfiguration` headers (or `ByteSource` / `PrefetchProxy` endpoints) to VPlayer's `probe(url:network:...)` and `extractThumbnail(url:network:...)` facades once exposed by VPlayer.

## Scope

In scope (for future implementation after plan approval):

- `Packages/VanmoCore/Sources/VanmoCore/Player/Disc/`: pure-Swift read-only UDF 2.50 / ISO-9660 directory and extent reader over random-access sources (local `FileHandle` and remote `PrefetchByteSource` / `SMBService`), reusing `BDMVPlaylistParser` to locate `.mpls` playlists and `.m2ts` extent slices.
- `Vanmo/Core/Player/` & `VanmoMac/Player/`:
  - Adapt unencrypted BDMV/ISO `.m2ts` slices into `ByteSource` segments for `VPlayer.open(segments:)`.
  - Keep `AVPlayerEngine` for standard/FairPlay HLS `.m3u8` and evaluate explicit VPlayer HLS playlist routing for codecs unsupported by `AVPlayer`.
- `Vanmo/Core/Metadata/` & `VanmoMac/Metadata/`:
  - Pass `StreamingRequestHeaders` through `NetworkConfiguration` (for direct authorized URLs such as Baidu `dlink`) or `PrefetchProxy` / `ByteSource` (for `smb://`, `ftp://`, `sftp://`, and Google Drive) into VPlayer probe and thumbnail APIs.

Out of scope:

- Modifying VPlayer SDK code directly from this repository.
- Integrating GPL libraries (`libsmbclient`, `libdvdcss`) or `libbluray` / BD-J menu navigation.
- AACS / BD+ encrypted Blu-ray decryption.

## Planned Slices

### 1. Unencrypted ISO Disc Reader (`VanmoCore`)

- Implement a read-only UDF 2.50 / ISO-9660 parser in pure Swift (no C/GPL dependencies) backed by a seekable byte-reader protocol.
- Parse `BDMV/PLAYLIST/*.mpls` bytes from the ISO image via `BDMVPlaylistParser`, map each `DiscSegmentRef` (`BDMV/STREAM/*.m2ts`) to its physical byte extents inside the ISO, and expose each clip as an isolated `ByteSource` slice.
- Present explicit typed errors for AACS/BD+ encrypted discs or unsupported menu-only structures, aligned across iOS and macOS.

### 2. HLS `.m3u8` Ownership and Routing Boundary

- Keep `AVPlayerEngine` as the primary path for standard adaptive HLS and Emby/Jellyfin/Plex transcode playlists (`EmbyHlsResourceLoader` + `HlsSegmentFixServer`) unless codec/playback failures require VPlayer's explicit HLS playlist channel.
- When routing `.m3u8` to VPlayer (once VPlayer's explicit playlist opt-in lands), forward custom headers and timeouts via `NetworkConfiguration`, keep `tls_verify=1` and `protocol_whitelist`, and do not route `.m3u8` playlists through `PrefetchProxy`.

### 3. Authenticated Probe and Thumbnail Wiring

- Consume VPlayer's `probe(url:network:probe:timeout:)` and `extractThumbnail(url:network:time:maximumPixelSize:timeout:)` overloads once released in VPlayer's binary XCFramework, or route `smb://` / `ftp://` / `sftp://` / Bearer sources through `PrefetchProxy` / `ByteSource` adapters.
- Verify no raw `smb://` or unauthenticated header-requiring URL reaches `VPlayer.probe(url:)` directly.

## Verification Steps and Required Evidence

- `VanmoCore` unit tests (`swift test --package-path Packages/VanmoCore`) covering pure-Swift UDF directory/extent parsing, encrypted-disc rejection, and slice offset bounds.
- `./init.sh --full` passing both iOS Simulator and macOS Debug builds with zero GPL symbols (`_smbc_`, `--enable-gpl`) in the built app binaries.
- Manual/Simulator verification on iOS Simulator and macOS for unencrypted BDMV/ISO playback, HLS `.m3u8` playback, and remote cover/probe extraction.

## Risks and Open Decisions

- **ISO scope**: Decide whether unencrypted DVD `.iso` (`VIDEO_TS/*.VOB`) needs mapping in the same UDF/ISO-9660 slice or should remain explicitly unsupported.
- **VPlayer dependency timing**: Slice 2 (VPlayer HLS fallback) and direct `NetworkConfiguration` overloads in Slice 3 depend on the corresponding VPlayer Phase 4 updates and rebuilt XCFrameworks.
- **Remote ISO throughput**: Random UDF metadata reads over high-latency SMB/WebDAV links require bounded read caching so directory parsing does not stall startup.

## Progress Log

- 2026-11-30: Plan created (`Not started`); no source code or build files modified.

## Next Step

Await decision on whether to implement VPlayer Phase 4 (`probe`/`extractThumbnail` `NetworkConfiguration` overloads and explicit HLS `.m3u8` support) and pure-Swift UDF `.iso` parsing before or after the initial `VPlayer` integration into Vanmo.

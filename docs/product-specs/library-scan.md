# Library Scan and File Covers

**Product area:** Vanmo and VanmoMac Home scanned libraries, Files browser  
**Source scope:** Shared `VanmoCore` scan, identification, clustering, and thumbnail cache; iOS and macOS connect and Files UI.

## User-Visible Behavior

Saving or activating a non-metadata file/cloud connection (`ConnectionType.requiresManualDirectorySync == true`: SMB, WebDAV, AList, local folder, cloud drives, FTP/SFTP, and similar) automatically runs a **shallow root scan** (`depth 0` + `depth 1`, probing one extra level into season subfolders of top-level show folders without pruning deeper items) on first connect (`hasLocalMediaItems == false`). Reconnecting when local rows already exist stays connect-only (resuming missing posters only).

Users may also open the manual **Library Sync (`同步到媒体库`)** selector from the browser toolbar, sidebar, or context menu to cross-folder select one or more videos and/or folders. Submitting the selection asks whether to:
- **Import by folder structure (unmerged):** classifies only strict `Show (optional year)/Season/video` directories as `.tvEpisode` (multi-season shows grouped under their show root directory, episodes ordered via `localizedStandardCompare`); all other videos are imported as `.movie` without filename-based episode clustering. Same-path items that already have resolved metadata skip duplicate metadata lookup.
- **Merge into a TV show (Season 1 only):** opens the merge configuration screen showing an icon-only (no cover) episode list in selection order. Users can drag items or enter a target 1-based position to reorder immediately, and edit the show title (prefilled with the folder name when exactly one folder is selected) with a warning that the title drives poster/logo/backdrop/overview metadata.

Supported season folder variants include English (`Season 01`, `S01`, `S1`, `Series 1`), specials (`Season 00`, `Specials`, `SP`, `特别篇`, `番外`, `番外篇`, `花絮`, `OVA`, `OAD`, etc. → season 0), Chinese numerals/digits (`第零季`, `第一季`–`第九十九季`, `第1季`, `第1部`, `第1期`), Japanese/Korean (`1期`, `第1シーズン`, `シーズン1`, `시즌 1`), and 1–2 digit numbers (`0`, `00`, `1`, `01`–`99`), while rejecting 3+ digit numbers such as `100` or `2024`. Both half-width `(YYYY)` and full-width `（YYYY）` trailing year suffixes are parsed and preserved for TV shows and movies.

Merged episodes do **not** trigger per-episode Wikidata/Fanart lookup; each episode stores its filename and video frame cover (or Baidu Netdisk official `filemetas thumb=1` thumbnail). Only the final confirmed show title runs a single TV-show metadata lookup whose artwork populates `seriesPosterURL`, `logoURL`, and `backdropURL` without overwriting episode `posterURL`. Tapping a manually merged show opens the full `MediaDetailView` / `MacMediaDetailView`.

Repeat sync from a saved connection reuses the same selector incrementally. Merging under the same connection and normalized (trimmed, case-insensitive) show title replaces that show's episode list (add/remove/reorder). Unselected library items outside that show remain intact. Emby, Jellyfin, Plex, IPTV, and DLNA keep their existing server flows.

**Current acceptance status:** Completed. Shared tests cover identification, clustering, shallow options, resume-cover trigger, path-key, thumbnail cache, Google/Baidu streaming-header routing, Baidu official `thumbs` parse order, and official-poster skip-keyframe. A 2026-09-09 iOS SMB walk recorded first-connect shallow scan, four KSPlayer covers, Files play after close-drain, reconnect `connectOnly`, and Home/scanned posters opening the tapped item. A 2026-09-11 iOS Simulator Baidu walk recorded official `filemetas` thumbs (`hasThumb=true`, `skipKeyframe`, no 20s prefetch timeout), one `dlink` play (`skip prefetch`, KSPlayer `readyToPlay`), reconnect `resumeCovers` only, cancelable deep directory sync, and LocalStore cleanup after delete. The same day, Vanmo-macOS re-authenticated an imported Baidu connection, listed 19 Files entries, inserted 4 local catalog rows, and played with `KS official download link, skip prefetch` plus `load complete`. A 2026-09-13 iPhone 17 Pro Simulator Google Drive walk recorded first-connect `shallowRoot inserted=1`, Bearer prefetch `extractOK` (`engine=ksplayer-me`, about 5.6s), Home keyframe poster, and reconnect `skipScan reason=connectOnly`. A 2026-09-14 Vanmo-macOS walk recorded reconnect `connectOnly`, then `resumeCovers` plus the same prefetch keyframe path (`extractOK`, about 5.7s). Scanned `MediaItem` rows and JPEG covers stay on-device; CloudKit syncs the connection and later `CloudMediaState` only. Other cover surfaces are out of scope and are not required to close this acceptance.

## Acceptance Criteria

1. A new local file-based connection with videos in the root or one folder down appears on Home as Movies and/or TV.
2. A new local file-based connection whose outermost path has no videos does not show a Home library row.
3. `咒术回战第01集.mp4` through `第05集` in one folder become one show titled 咒术回战, with episode titles "第 1 集" … "第 5 集" (or the English episode label).
4. A sidecar movie or extra in that folder is not forced into the show.
5. Two folders with the same show name stay two shows.
6. Scanned items without a server poster receive a local keyframe image when extraction succeeds.
7. Files video rows show that frame when available and the existing file icon when not.
8. Manual deep directory sync and media-server artwork are unchanged.
9. Reopening a connection that already has local rows does not scan the remote tree again.
10. Reopening a connection that has local rows with missing posters resumes cover extraction only.
11. Home and scanned-library detail navigation opens the item that matches the tapped poster.

## Evidence Rules

- Package tests prove parser, cluster, grouping, shallow options, and cache-key behavior.
- An app Debug compile proves the iOS and macOS UI wiring.
- A real NAS first-connect walk is optional for grade B and required before claiming production readiness for a specific protocol.

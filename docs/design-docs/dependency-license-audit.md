# Dependency License Audit (GPL Copyleft and Other Licensing Risks)

**Status:** Proposed (audit findings recorded; remediation path not decided)  
**Decision area:** Dependency licensing, distribution channels, third-party terms  
**Date:** 2026-11-20  
**Update trigger:** Any change to `project.yml` packages, `Packages/VanmoCore/Package.swift`, the resolved KSPlayer or FFmpegKit version, the distribution channel (TestFlight, App Store, direct download), or repository visibility  
**Related:** [`../SECURITY.md`](../SECURITY.md) (Dependencies and Review), [`../../ARCHITECTURE.md`](../../ARCHITECTURE.md), [`../exec-plans/tech-debt-tracker.md`](../exec-plans/tech-debt-tracker.md)

This is an engineering audit, not legal advice. Confirm conclusions with qualified counsel before a public release.

## Summary

- The distributed iOS and macOS apps form a **GPL-3.0** combined work. Four components carry the copyleft: KSPlayer 2.3.4 and the FFmpegKit packaging (both GPL-3.0, no "or later" grant), the FFmpegKit prebuilt FFmpeg libraries (configured with `--enable-gpl --enable-version3`, GPL-3.0-or-later), and Samba `libsmbclient` (GPL-3.0-or-later).
- Replacing KSPlayer alone does not remove the GPL obligation while the FFmpegKit prebuilt binaries remain.
- Distributing the app (TestFlight, App Store, or an IPA from `build_ipa.sh`) requires offering the complete corresponding Vanmo source under GPL-3.0 to recipients. The App Store terms are widely considered incompatible with GPL-3.0.
- No third-party attribution (MIT, BSD, ISC, Apache-2.0 `NOTICE`) ships in the app or the repository.
- `Package.resolved` is git-ignored, so the exact dependency versions of a given build cannot be reproduced from the repository.

## Method and Evidence

Sources inspected on 2026-11-20:

- Declared dependencies: `project.yml` `packages`, `Packages/VanmoCore/Package.swift`.
- Resolved graph: Xcode `SourcePackages/workspace-state.json` (17 source packages, 26 FFmpegKit binary targets).
- License files of every checkout under `SourcePackages/checkouts`.
- Embedded frameworks in the iOS Simulator Debug product (`./scripts/check-app-build.sh ios-simulator` output), and the Xcode Debug products `Debug-iphoneos/Vanmo.app` and `Debug/Vanmo-macOS.app` in local DerivedData (not script evidence).
- Linked symbols in the device `Vanmo.debug.dylib` (`nm -gU`): 188 exported `smbc_*` symbols and `vkCreateInstance`; no `mpv_create`.
- FFmpeg configure flags read with `strings` from the device slice `FFmpegKit/Sources/Libav*.xcframework/ios-arm64` (static `ar` archives).
- FFmpegKit build plugin `Plugins/BuildFFmpeg/main.swift` (GPL toggle logic).
- Repository scan: license headers in Swift sources, tracked fonts, Lottie JSON, media, images, agent skill directories, `.gitignore`, `Config/Secrets.xcconfig`, `Info.plist` credential references, external API hosts.

Every FFmpegKit xcframework slice (iOS device, iOS Simulator, macOS) is a static `ar` archive, so the library code is linked into the app executable. The `*.framework` folders in Debug products are small Xcode-generated stubs (`libsmbclient.framework` is about 51 KB on device). Release and archive output was not inspected. macOS links the same KSPlayer and FFmpegKit products (`project.yml` `Vanmo-macOS` target), and its Debug product carries the same library set plus `libbluray`. Of the 26 FFmpegKit binary targets, `libmpv` is not linked (KSPlayer uses only the `FFmpegKit` product).

## Copyleft Components

| Component | License | How it ships | Evidence |
|---|---|---|---|
| KSPlayer 2.3.4 (`kingslay/KSPlayer`, `majorVersion: 2.2.0`) | GPL-3.0 | SPM source, compiled into both apps | Package `LICENSE` |
| FFmpeg (`Libavcodec`, `Libavformat`, `Libavfilter`, `Libavutil`, `Libswscale`, `Libswresample`, `Libavdevice`) | GPL-3.0-or-later | FFmpegKit static archives, statically linked | Device binary strings: `--enable-gpl`, `--enable-version3`, `--enable-libsmbclient`, `license: GPL version 3 or later` |
| `libsmbclient` (Samba) | GPL-3.0-or-later | FFmpegKit static archive, statically linked (both apps) | 188 `smbc_*` symbols in the device app binary; `--enable-libsmbclient` in FFmpeg; the FFmpegKit plugin builds it only when GPL is not disabled (`BaseBuild.disableGPL` removes `libsmbclient` and `readline`) |
| FFmpegKit packaging (`kingslay/FFmpegKit` 6.1.4, `from: 6.1.3` via KSPlayer) | GPL-3.0 | Transitive dependency of KSPlayer | Package `LICENSE` |

Other FFmpegKit libraries linked into the app, all compatible with a GPL-3.0 combined work (versions and exact built subsets not verified):

| License | Libraries |
|---|---|
| LGPL | gmp and nettle/hogweed (LGPL-3.0+ or GPL-2.0+), gnutls (LGPL-2.1+), fribidi (LGPL-2.1+), libplacebo (LGPL-2.1+), libzvbi (mainly LGPL-2.1+, some upstream files GPL-2.0+ or BSD; verify the built subset), libbluray (LGPL-2.1+, macOS only) |
| MPL-2.0 | libsrt |
| Permissive | libass (ISC), harfbuzz, fontconfig, lcms2 (MIT-style), freetype (FTL or GPL-2.0+; FTL requires documentation credit), dav1d (BSD-2), MoltenVK (Apache-2.0), shaderc_combined (Apache-2.0 shaderc bundling glslang under BSD-3/MIT-style terms and SPIRV-Tools under Apache-2.0) |

These LGPL libraries are statically linked. A future closed-source distribution must also satisfy LGPL relinking terms (supply object files or switch to dynamic frameworks).

## Permissive Dependencies

| License | Packages |
|---|---|
| MIT | Kingfisher 8.14.0, SWXMLHash 8.1.1, SMBClient (`thatcube` fork `d8baadc`), Citadel 0.12.1, BigInt 5.7.0 |
| Apache-2.0 | lottie-ios 4.6.1, yandex-login-sdk-ios 3.2.0, swift-nio 2.101.3, swift-nio-ssh 0.3.6 (`Wellz26` fork), swift-crypto, swift-log, swift-asn1, swift-atomics, swift-collections, swift-system |

swift-nio, swift-crypto, swift-log, and swift-asn1 ship `NOTICE` files whose content Apache-2.0 requires to be reproduced in distributions.

## Obligations Triggered by Distribution

1. **Corresponding source.** Recipients of the app must be able to obtain the complete corresponding source of Vanmo, including build scripts, under GPL-3.0. Because KSPlayer and FFmpegKit grant GPL-3.0 without "or later", the combined work can be conveyed only under GPL-3.0. Vanmo's own `LICENSE` is Apache-2.0, which is one-way compatible with GPL-3.0, so licensing the combined work under GPL-3.0 is possible. Whether the repository `dl-Yang/Vanmo` is public was not verified in this audit. If it is private and builds have been distributed, the obligation is currently unmet.
2. **License text and source offer in the app.** GPL-3.0 requires the license text and a way to obtain the source to accompany the object code. The app has no licenses or acknowledgements screen.
3. **App Store compatibility.** App Store usage rules (device limits, no redistribution) conflict with GPL-3.0's no-further-restrictions clause and the section 6 installation-information requirement for user products. VLC was removed from the App Store in 2011 after a copyright holder objected. KSPlayer's README asks users to honor the GPL and sells an LGPL edition.
4. **Modified GPL code.** Any patch to KSPlayer (for example the HDR metadata crash fix in [`../exec-plans/active/2026-11-19-ios-bugfix-batch.md`](../exec-plans/active/2026-11-19-ios-bugfix-batch.md)) must keep the original notices, carry a dated modification notice (GPL-3.0 section 5), and be published with the rest of the source.

## Reproducibility Gaps

- `.gitignore` ignores `Package.resolved`. KSPlayer floats within `majorVersion: 2.2.0` and FFmpegKit within `from: 6.1.3`, so neither the exact source of a shipped build (a GPL requirement) nor the dependency license set is pinned in git.
- `.gitignore` ignores `Packages/*` except `Packages/VanmoCore/`. A vendored package such as `Packages/KSPlayer` needs an explicit `!Packages/KSPlayer/` exception or it will not be committed.

## Other Licensing and Terms Risks

| Risk | Severity | Detail |
|---|---|---|
| Missing third-party attribution | Medium | MIT, BSD, ISC, FTL, and Apache-2.0 require copyright and license notices in binary distributions; the four Apache `NOTICE` files above are not reproduced anywhere |
| Box and pCloud client secrets in the shipped bundle | Medium (documented exception) | `Info.plist` resolves `$(VANMO_BOX_CLIENT_SECRET)` and `$(VANMO_PCLOUD_CLIENT_SECRET)` at build time. `SECURITY.md` already records that compiled values stay extractable and treats Box as a controlled exception because Box has no public-client flow. Provider terms that require confidential secrets still apply |
| Google Drive restricted scope | Medium | `OAuthProviderConfiguration` requests `https://www.googleapis.com/auth/drive.readonly`, a restricted scope. Public release needs Google OAuth app verification and may require a CASA security assessment depending on how data is handled; without verification users see an unverified-app warning and the user cap applies |
| Third-party brand marks | Medium-low | Connection icons (`MacConn*` asset sets, `VanmoMac/Resources/ConnectionIcons/*.png`) reproduce Google Drive, OneDrive, Box, Plex, Emby, Jellyfin, Baidu Netdisk, 115, Quark, MEGA, Yandex Disk, pCloud, Aliyun Drive, fnOS, and AList marks. Each owner's brand guidelines apply, and App Review guideline 5.2.1 covers third-party intellectual property |
| Platform API terms | Low-medium | Baidu Netdisk Open Platform requires an approved application; the plex.tv API used for sign-in and resources is not a published public API |
| OpenSubtitles | Low | The API key is user-supplied. An app-embedded key would require registering Vanmo as an API consumer and following OpenSubtitles terms |
| Asset provenance not recorded | Low | `Vanmo/Resources/loadingSpinner.json`, `VanmoMac/Resources/loadingSpinner.json`, and `file/animation loading.json` carry no author metadata (`nm: Comp 1`); the `DefaultHeroBackdrop` particle image has no recorded source |
| Repository-only third-party material | Low (only if the repository is public) | Agent skills under `.cursor/skills`, `.codex/skills`, and `.agents/skills` (Figma skills, `ui-ux-pro-max`) have no license files; `assets/figma/MediaDetail.png` is a design capture that may include film artwork |
| Tester personal data | Privacy | The untracked `crash/feedback.json` contains a tester email address. `crash/` is neither tracked nor git-ignored, so nothing prevents an accidental commit |

Not a risk in the current code: the app does not call the TMDB API directly (TMDB IDs come from Emby, Plex, and NFO data), so TMDB attribution terms do not apply. `Config/Secrets.xcconfig` is tracked but holds only empty values, and `./scripts/check-architecture-guards.sh` enforces that.

## Remediation Options

1. **Accept GPL-3.0 and operate Vanmo as open source.** Publish the repository, commit `Package.resolved`, add an in-app licenses screen with the GPL text, third-party notices, and a source link. This resolves every GPL item except App Store compatibility and is the lowest-cost path for TestFlight, sideloading, or direct macOS distribution.
2. **Remove all GPL components (required for closed source, recommended for the App Store).** Replace KSPlayer with its paid LGPL edition or an LGPL player (VLCKit, or an LGPL build of MPVKit), and replace the FFmpegKit prebuilt binaries with an LGPL build without `libsmbclient` (the FFmpegKit plugin supports disabling GPL). iOS SMB playback currently uses KSPlayer's libsmbclient path and would need another route. LGPL relinking and permissive attribution obligations remain.
3. **Required under either option:** add third-party attribution including `NOTICE` content, pin dependencies by committing `Package.resolved`, record asset provenance, and keep this audit current.

## Open Decisions

- Distribution model: open-source GPL distribution versus App Store or closed-source distribution.
- Repository visibility of `dl-Yang/Vanmo`.
- How to patch KSPlayer 2.3.4 if it stays (vendored local package versus fork), tracked in the 2026-11-19 bug-fix plan.

## Re-audit Procedure

1. List resolved packages and binary targets from `SourcePackages/workspace-state.json`, and read each checkout's license file.
2. After `./scripts/check-app-build.sh ios-simulator`, list `Vanmo.app/Frameworks`, and check linked code in a device build with `nm -gU Vanmo.debug.dylib | rg -c " _smbc_"`.
3. Read FFmpeg flags from the device slice, for example `strings -a FFmpegKit/Sources/Libavcodec.xcframework/ios-arm64/Libavcodec.framework/Libavcodec | rg -o -- "--enable-gpl|--enable-version3|--enable-nonfree|--enable-libsmbclient"`.
4. Re-scan tracked fonts, animations, images, and license headers with `git ls-files` and `rg`.

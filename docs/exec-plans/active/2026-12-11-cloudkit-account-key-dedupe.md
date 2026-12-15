# CloudKit account-key dedupe for OAuth and Plex

**Status:** In progress
**Plan type:** Bug fix / sync
**Related product spec:** none

## Objective

Stop CloudKit from keeping a new `SavedConnection` every time an OAuth drive or Plex server is authorized. Connections that do not use a host password share one CloudStore row per real account.

## Scope

- Add optional `SavedConnection.accountKey`.
- OAuth identity is `type + accountKey`. The key is the provider user id. pCloud also includes the API host. The placeholder host `oauth` is not an identity.
- Plex identity is `clientIdentifier + account name` when `accountKey` is present. The selected endpoint URI stays a normal field. Plex rows without `accountKey` keep the existing host identity.
- Password protocols keep `type + host + port + username`.
- Login on iOS and macOS reuses the matching row and writes the new token onto the row that collapse keeps.
- Launch and foreground fill `accountKey` when this device already has a local token.
- Collapse still deletes the extra CloudStore row and remaps local media, bookmarks, progress keys, and Keychain slots.

## Out of Scope

- iCloud Keychain and storing tokens in CloudKit.
- Deterministic connection UUIDs.
- Merging local folders.
- A signed two-device CloudKit walk. Simulator Debug is not that evidence.

## Verification

1. `swift test --package-path Packages/VanmoCore --filter 'ConnectionIdentityTests|OAuthAccountIdentityTests'`
2. `swift test --package-path Packages/VanmoCore`
3. `./scripts/check-cloud-sync-multiplatform-scope.sh`
4. `./scripts/check-harness-docs.sh`

## Risks

- Provider identity calls use the existing OAuth scopes. A provider that does not return a user id leaves `accountKey` empty, and that row stays unmerged until a later login succeeds.
- Historical duplicates merge only after each copy receives the same `accountKey`. A device without the local token cannot discover the provider id.
- Plex account rename changes `accountKey` and will not match the previous row.

## Progress

- 2026-12-11: `swift test --package-path Packages/VanmoCore` passed 393 tests, skipped 1 Keychain test, 0 failures. `SavedConnection.accountKey` is an optional string in the CloudKit model check. `./scripts/check-harness-docs.sh` passed. `./scripts/check-cloud-sync-multiplatform-scope.sh` failed on a pre-existing `project.pbxproj` drift (`CURRENT_PROJECT_VERSION`, PrivacyInfo file type, widget runpath) that this change does not touch. iOS and macOS app targets were not compiled in this session. Real CloudKit convergence on two devices is not recorded.
- 2026-12-11 review fix: Plex backfill no longer reuses one account lookup across rows. A later Plex login stamps `accountKey` onto an older row whose saved endpoint is any address still reported for that server. `ConnectionIdentityTests` passed 22 tests, 0 failures.

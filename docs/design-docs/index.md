# Design Documents Index

This index is the discoverable map of durable Vanmo design decisions.

## Accepted

- [`core-beliefs.md`](core-beliefs.md): product, architecture, evidence, platform, data, and agent-harness beliefs
- [`ui-design-standards.md`](ui-design-standards.md): required `ui-ux-pro-max` workflow and general iOS/macOS UI quality rules; Figma and existing tokens stay above skill output
- [`icloud-keychain-password-sync.md`](icloud-keychain-password-sync.md): connection passwords stay on-device Keychain; iCloud Keychain sync rejected; CloudKit passwords forbidden
- [`../../ARCHITECTURE.md`](../../ARCHITECTURE.md): implemented system map and hard boundaries

## Proposed

- [`dependency-license-audit.md`](dependency-license-audit.md): 2026-11-20 dependency license audit; the shipped apps are a GPL-3.0 combined work (KSPlayer, FFmpegKit, GPL-configured FFmpeg, Samba `libsmbclient`); remediation path not decided
- [`player-sdk-capability-roadmap.md`](player-sdk-capability-roadmap.md): independent player SDK as a separate project; macro capability requirements, P0/P1/P2 priorities, phased roadmap, and host integration contract for replacing the GPL playback stack; implementation not started
- [`wikidata-title-matching.md`](wikidata-title-matching.md): localized-title lookup gap for the 2012 Japanese drama 《有钱男与贫穷女》; verified Q626515 evidence, year-scoring behavior, remediation options, and implemented 2026-12-25 fixes/fallbacks (external alias edit and optional manual alias/QID UI remain follow-ups)

## Deprecated

- [`ui-desgin-style.md`](ui-desgin-style.md): superseded by [`ui-design-standards.md`](ui-design-standards.md); filename retained so the old path still resolves

## Maintenance Rules

- Give each new document a status, decision area, date, and update trigger.
- Keep proposals separate from accepted implementation.
- Deprecate superseded documents with a replacement link instead of leaving conflicting guidance.
- Link active execution plans and product specs to the design documents they depend on.
- Update `ARCHITECTURE.md` when a decision changes an implemented architectural boundary or risk.

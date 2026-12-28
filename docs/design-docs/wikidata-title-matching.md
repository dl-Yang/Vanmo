# Wikidata Localized-Title Matching — Rich Man, Poor Woman (2012)

**Status:** Implemented (2026-12-25; external Wikidata alias edit and manual QID/alias UI remain optional follow-ups)  
**Decision area:** Metadata entity resolution  
**Date:** 2026-12-25  
**Update trigger:** Any change to title normalization, Wikidata entity discovery, fallback sources, or the acceptance evidence for localized-title matches  
**Related:** [ARCHITECTURE.md](../../ARCHITECTURE.md#L384)

## 1. Decision Needed

Should Vanmo continue to discover Wikidata entities only through `wbsearchentities`, or add a fallback for localized titles that are absent from Wikidata labels and aliases?

The investigated input was the 2012 Japanese television drama 《有钱男与贫穷女》. The reporter expected Vanmo to find it and said the title could be found through Wikipedia.

## 2. Findings

### 2.1 The Wikidata entity exists and passes Vanmo's type rule

[Q626515](https://www.wikidata.org/wiki/Q626515), *RICH MAN, POOR WOMAN*, is a valid match candidate:

- `P31` (instance of) includes `Q5398426` (television series), which is in Vanmo's accepted TV type set.
- `P580` (start time) is 2012-07-09.
- The Chinese labels use the English title, including `RICH MAN, POOR WOMAN` under `zh-hans`.
- The Chinese aliases are `多金社長小資女` and `窮小姐x富哥哥`; neither contains `有钱男与贫穷女` nor its traditional-script form.
- The entity has a `zhwiki` sitelink to the page `RICH MAN, POOR WOMAN`.

### 2.2 The current lookup stops at entity search

`LibraryMetadataEnricher` passes the title, year, and media kind to `WikidataClient.fetchMetadata`. For a TV item it uses `showTitle` when available and sets `isTV=true`.

`WikidataClient` then:

1. Sends the title unchanged to `wbsearchentities`; it searches Wikidata labels and aliases, not Wikipedia text.
2. Searches only `zh` and `en`, using the same search string for both languages. It does not translate the title, search Japanese, query Wikipedia, or use sitelinks for discovery.
3. Scores the candidates locally. A normalized label or alias match adds 6 points; a containment match adds 3. A TV keyword in the description adds 4 points when `isTV=true`, a description containing the requested year adds 4, and a neighboring year adds 1. There are also negative scores for mismatched media and strong non-media evidence.
4. After each language's batch, validates candidates scoring at least 9 through `P31` and returns the first accepted one. Only after all language searches does it retry lower-scoring candidates, with a minimum of 5 when a year is present and 6 without a year. No more than six QIDs are type-checked.
5. Fetches full entity metadata only after a candidate passes validation.

Live outputs on 2026-12-25:

| Request | Result |
| --- | --- |
| `wbsearchentities(search=有钱男与贫穷女, language=zh)` | No results |
| `wbsearchentities(search=有钱男与贫穷女, language=en)` | No results; the search string is still Chinese |
| `wbsearchentities(search=Rich Man, Poor Woman, language=zh)` | Q626515 is returned |
| `wbsearchentities(search=リッチマン、プアウーマン, language=ja)` | Q626515 is returned |
| `wbgetentities` for Q626515 | `P31` and `P580` are as listed above |
| Wikidata `action=query&list=search` with either Chinese title | No results |

Because the first two requests return no candidates, the current code never reaches Q626515, its `P31` check, or its year extraction.

### 2.3 The reported Wikipedia search result is not reproducible for this Chinese query

The distinction between Wikipedia and Wikidata is real: Wikipedia full-text search can find article content that is absent from Wikidata labels and aliases, and a Wikipedia page can carry a Wikidata QID. However, that did not make Wikipedia a proven fallback for this exact input:

- On recheck, `zh.wikipedia.org`'s `list=search` for `有钱男与贫穷女` reported 161 total hits, but the checked results did not include `RICH MAN, POOR WOMAN`.
- `action=opensearch` for the same text returned no results.
- Both `有钱男与贫穷女` and `有錢男與貧窮女` were missing as page titles, and neither had a redirect to the existing page.
- `en.wikipedia.org` search with the Chinese title returned no results.
- `RICH MAN, POOR WOMAN` does exist on Chinese Wikipedia and is connected to Q626515 through its sitelink.
- Japanese Wikipedia full-text search with the Japanese title `リッチマン、プアウーマン` returns the corresponding page.

The reporter's exact Wikipedia edition, query, and result URL were not captured. The reported success may have used the English title, the Japanese title, a different wiki, or a general web search that led to a wiki page. The Chinese Wikipedia API could not be reached during the first investigation pass because of timeouts; a later recheck succeeded. These results must not be presented as proof that searching the Chinese title will resolve to Q626515.

### 2.4 Year is a hint, not a search filter

Year is never sent to `wbsearchentities`. It only affects candidate scoring when the candidate description contains that year. After an entity is selected, `extractYear` reads `P580` first for TV and `P577` first for movies, but does not compare the extracted value with the requested year.

Q626515's English description, `Japanese television drama`, does not contain 2012. With the English title, `isTV=true`, and year 2012, the exact-title and TV-keyword points still allow it to pass. With `isTV=false`, the TV result loses 2 points and falls below the threshold.

Two input conditions still need field-level confirmation from the failing device:

- The lookup title must be the bare show title. `WikidataClient` only trims whitespace, so a suffix such as `(2012)` that survives upstream parsing is searched verbatim.
- The media item must be classified as a TV show or episode (`isTV=true`). If it is classified as a movie, even the English-title path fails.

## 3. Options

### Option A — Add the missing Chinese alias to Wikidata

Add `有钱男与贫穷女` as a `zh` alias on Q626515. Existing `wbsearchentities(language=zh)` requests would then return the entity and the rest of the current path could proceed.

This is the smallest fix and helps every consumer of Wikidata. Its limits are that it depends on an external data edit, applies only to aliases that are added, and requires a reliable source for the alias. The alias has not been added as part of this investigation.

### Option B — Add a conditional Wikipedia discovery fallback

Use Wikipedia only to propose a QID when direct Wikidata search finds no acceptable candidate:

1. Search the relevant Wikipedia edition with a reproducible query.
2. Read candidate pages' `pageprops.wikibase_item` values through a MediaWiki API request; article prose is not required.
3. Verify the QID with the existing `P31` rule and the date from `P580` or `P577`.
4. Fetch structured metadata through the existing Wikidata path and cache the resolved mapping.

This adds another external dependency and needs a bounded timeout. It should not be adopted for this case until the reported Wikipedia search can be reproduced and the returned page is shown to carry Q626515. A Wikipedia-based fallback also does not solve every missing-localized-title case by itself.

### Option C — Resolve by an external identifier when available

If the item already has a TMDB ID or IMDb ID, look up the Wikidata entity by that identifier, for example with a `haswbstatement` search. This avoids title ambiguity but does not help scanned files without an external ID.

### Option D — Curated alias or manual QID selection

Maintain a small local alias map or let a user select a QID explicitly. This is predictable but does not generalize, and manual selection adds UI and persistence work. It is suitable as an explicit recovery path, not the primary matcher.

## 4. Recommendation

1. Use the Wikidata alias correction for this specific title, after confirming a reliable source.
2. Confirm the actual Wiki query and the Vanmo item's title, year, and media type. Do not treat Wikipedia search as a verified remedy until those details are captured.
3. If broader coverage is still needed, implement fallback discovery only after a reproducible query exists, keep it behind the direct-search path, validate types and dates, and cache the result.
4. Keep Wikidata as the authoritative source for structured metadata and artwork identifiers.

No Wikidata data was changed for this investigation.

## 4.1 Implementation Update (2026-12-25)

Based on the confirmed strategy (fix bugs + external-ID/multilingual/conditional Wikipedia discovery without hardcoding unverified results or adding third-party translation APIs), `WikidataClient` and `LibraryMetadataEnricher` were updated to:

1. Strip trailing half-width `(YYYY)` and full-width `（YYYY）` suffixes before search and extract the year when none was passed upstream.
2. Accept direct `Q\d+` entity IDs in `fetchMetadata` (supporting explicit QID lookup).
3. Pass `target.tmdbID` from `LibraryMetadataEnricher` and resolve external identifiers via `haswbstatement` (`P4983` TV TMDB, `P4947` Movie TMDB, `P345` IMDb) before title search, validated against `P31`.
4. Expand `wbsearchentities` search languages to `zh`, `en`, `ja`, `ko` (prioritizing `ja` for kana queries and `ko` for Hangul queries).
5. Validate candidates via `wbgetentities(..., props: "claims")` for both `P31` media type and `P580`/`P577` release year: exact year wins immediately, `±1` year is kept as a fallback if no exact match exists, and `>= 2` year mismatch is rejected (preventing a 2018 remake from matching a 2012 query).
6. Add a conditional Wikipedia discovery fallback (`generator=search`, `prop=pageprops`, `ppprop=wikibase_item`, 8s timeout) when direct Wikidata search finds no match, validating every candidate QID with the same `P31` + year rule and fetching only structured Wikidata fields (no Wikipedia prose is stored). Non-cancellation fallback errors are logged and do not turn clean misses into failures.

Adding a missing alias directly to Wikidata Q626515 and adding an optional UI prompt for manually entering an alias/QID remain separate follow-up tasks.

## 5. Open Questions and Evidence Gaps

- Which Wikipedia edition and exact query produced the reported search hit, and what URL did it open?
- What title string, year, and `isTV` value did the failing Vanmo item actually pass to `WikidataClient`?
- Was a network error or a clean "not found" logged for the failing item?
- Can the Japanese Wikipedia search route be used as a fallback after a verified title-translation step? This has not been tested in the app.

## 6. Acceptance Checks for a Future Implementation

- With the alias correction in place, title `有钱男与贫穷女`, year 2012, and `isTV=true` resolve to Q626515.
- The 2018 South Korean series is not selected for the 2012 query.
- The entity search still respects the accepted film and TV instance types.
- A suffix such as `(2012)` is removed before the title search, or an explicit decision is recorded that the upstream parser owns this.
- A fallback source failure does not change direct Wikidata matching or turn a clean miss into a false success.
- A resolved QID is cached and reused, and stored metadata contains only structured Wikidata fields rather than copied Wikipedia prose.

## Related Code and Evidence

- [Wikidata search, language list, and per-language acceptance](../../Packages/VanmoCore/Sources/VanmoCore/Metadata/WikidataClient.swift#L123-L207)
- [Candidate scoring and year bonus](../../Packages/VanmoCore/Sources/VanmoCore/Metadata/WikidataClient.swift#L492-L549)
- [Accepted TV and movie instance types](../../Packages/VanmoCore/Sources/VanmoCore/Metadata/WikidataClient.swift#L69-L101)
- [Year extraction from P580/P577](../../Packages/VanmoCore/Sources/VanmoCore/Metadata/WikidataClient.swift#L590-L597)
- [TV target selection and lookup input](../../Packages/VanmoCore/Sources/VanmoCore/Metadata/LibraryMetadataEnricher.swift#L31-L44)
- [Q626515](https://www.wikidata.org/wiki/Q626515)

# Film search

`film-search.js` defines the synchronous JSON entry `globalThis.meowfilmProcess(input)`. It has no module loader, network, storage or Node API dependency. The film search owner executes it in a dedicated `NativeJsonProgram` on QuickJS-NG 0.18.0, isolated from third-party script Runtime/Context state. Windows and iOS consume snapshots rather than executing the program.

| operation | input | output |
| --- | --- | --- |
| `site` | `query,aggregateRules,seasonRules,site,page,payload` | Complete mapped page, relevance, season hints and pagination metadata |
| `tmdb` | `query,payload` | Deduplicated movie/TV items |
| `fallback` | `query` | `{query}` with trailing digits removed, or an empty query |
| `detail` | `item,payload,today?` | Enriched item retaining the search poster and upstream identity |
| `display` | `siteItems,tmdbItems,siteOrder,searchCoverSite,previousOrder,previousRawOrder` | `{cards,rawCards}` from one deterministic grouping and association pass |

Site identities preserve the full site key and typed detail ID, including the distinction between `0` and `"0"`. Original rows remain available to the Node owner. Complete pages retain `(siteOrder,sitePage,seq)` ordering without fixed row strides. Aggregated cards use `work:<groupKey>`; raw cards retain source item identities. Unique TMDB binding checks both group and normalized display-title ambiguity.

The host supplies saved rules and the previous settled round orders. Before the first settlement, streaming results sort dynamically; later rounds retain old positions, recompute changed members and badges, and append sorted new keys. Display operates on copies and does not mutate cached TMDB items. Network scheduling, empty-search fallback admission, source cursors and lifecycle belong to the host.

The complete algorithm and handoff contract is [Film search](../../docs/common/film/search.md). Runtime ownership is documented in [film-playback](../../docs/runtime/film-playback.md); third-party provenance is recorded in [NOTICE](../../LICENSES/NOTICE.md).

For non-TMDB aggregate cards, `display` accepts `previousPosters` keyed by `displayKey`. Cover selection prefers a nonempty configured `searchCoverSite` cover, then a still-present previously locked cover, then the first nonempty cover in source order. TMDB aggregate episode-count remarks replace `textBadge` only for `tmdbType === 'tv'`; movie year badges are preserved.

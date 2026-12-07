# Film playback owner

This package owns local film sessions, source discovery, data caching, rule execution, playback selection, history, manual bindings and source blocks. It borrows explicit provider ports and returns standard Cat play payloads to native clients. Native clients own decoding, rendering, audio output and system media sessions.

| Component | Responsibility |
| --- | --- |
| Rules service and `rules.js` | Shared SQLite rule reads, immutable snapshots, QuickJS normalization, preview and recognition adapters |
| Search service | Independent source cursors, streaming snapshots and deterministic `film-search` operations |
| Data/cache owners | Request coalescing, source/account/configuration validity, metadata component persistence, share expansion and address resolution |
| Session candidates/browsing | Content admission, reusable recognition, source/line/season directories and smart lists |
| Session selection | Cached/history/manual/search stages, deterministic candidate ranking and single-roundtrip resolve |
| Library | Typed history, manual bindings, blocks, preferences and preview selection relations |
| Stream cleaner | Scoped localhost HLS rewriting and supported ClearKey/CENC decryption with deterministic release |

`createFilmRulesService` reads native-owned shared rules in App composition; standalone runtime mode owns its rule writes. Snapshots are frozen and bound to their reusable native executor through a private WeakMap. The execution revision includes rule content and program/kernel/Unicode identity, independently of storage CAS. Search-to-playback handoff captures the actual search snapshot, never client-supplied rule authority.

Ordinary page stop prevents new scheduling and stale publication while accepted finite I/O settles into its owner cache. Long streams close immediately; source/account revocation and module close interrupt the affected scope and await physical drain. Stream routes have no idle expiration. Native media identity does not become a Node media lease.

The authoritative algorithms are [Film playback](../../docs/common/film/playback.md) and [Film search](../../docs/common/film/search.md). Operations, snapshot fields and current implementation differences are documented in [the runtime contract](../../docs/runtime/film-playback.md). Third-party provenance is recorded in [NOTICE](../../LICENSES/NOTICE.md).

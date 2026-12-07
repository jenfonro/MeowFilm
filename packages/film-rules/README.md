# Film rules

`film-rules.js` provides `globalThis.meowfilmProcess(request)` for rule normalization and execution. `playback-rules.js` adds content matching, canonical titles, metadata hints, file coordinates and quality recognition. The runtime executes both on QuickJS-NG 0.18.0 through `@meowfilm/script-host/native-json`, with a dedicated reusable program, Runtime and thread independent from user scripts.

Windows and iOS own rule editing and persistence in shared SQLite `film_rule_groups/film_rules`, with `owner_revisions` CAS and value-free `POST /v1/settings/changed` notifications. The runtime reads the same relations, normalizes rules and captures immutable execution snapshots. Factory defaults come only from `defaults.json`; clients do not own separate defaults or execution engines. The standalone runtime ownership mode is described in [film-playback](../../docs/runtime/film-playback.md#规则与搜索).

| operation | input | output |
| --- | --- | --- |
| `defaults` | none | `{rules}` |
| `save` | full `rules` | Normalized `{rules}` |
| `restore` | `section,rules` | Selected defaults merged with the supplied draft |
| `newMatch` | `pattern,replace` | Parsed matching row or null |
| `newClean` | `pattern` | Normalized cleaning input |
| `process`／`preview` | `rules,request:{section,text,query?}` | Rule result |
| `recognition.canonical` | `rules,title,contentKind,query?` | `{value}` with keyword, session key and season |
| `recognition.content` | `rules,rows,target` | `{value:boolean[]}` for content membership |
| `recognition.matches` | `rules,rows,target,contentIdentity?` | `{value:boolean[]}` for smart selection |
| `recognition.candidates` | `rules,detail,target,source,panMappings?` | `{value:[...]}` with per-file text, coordinates and quality |
| `recognition.batch` | `rules,requests` | Ordered `{value:[...]}` for canonical／metadata／match／season requests |

The five groups are `episodeCleanRegexRules`, `episodeRules`, `movieRules`, `aggregateRegexRules` and `seasonRules`; sections are `episode/season/movie/search`. Empty groups remain empty. Matching is first-hit; cleaning is cumulative; stateful `g/y` expressions reset before use. Invalid regex syntax remains a row-level execution diagnostic rather than preventing persistence.

Results retain input, processed and rewritten text, matched rule index, previews, errors, group key and query-tail protection. Output uses `rewrittenText ?? processedText`. Preview text with isolated UTF16 code units is transported as its complete UInt16 array, including nested diagnostics; persisted rule text remains Unicode scalar strings.

Node retains protocol decoding, stable IDs, hashing, metadata coordinate mapping and scheduling. The pure program owns text normalization, type/year/season conflict checks, folder season inference and quality recognition. Owner-confirmed `contentIdentity` proves content membership only; it does not override season, type, year or explicit upstream ID conflicts.

Complete behavior is specified in [Film playback](../../docs/common/film/playback.md) and [Film search](../../docs/common/film/search.md). Third-party provenance is recorded in [NOTICE](../../LICENSES/NOTICE.md).

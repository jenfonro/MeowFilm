# Novel rules

`novel-rules.js` is one synchronous, application-owned JSON program defining
`globalThis.meowfilmProcess`. The program has no Node, network, storage or browser
dependency. The workspace package `@meowfilm/novel-rules` exports `novelRuleSource`
from `index.js`, which reads the fixed application-owned program. The source
module's Node owner executes it with `NativeJsonProgram`; both clients use
`source.runtime.rules.process {request}` (`POST /v1/source/rules.process`) and do
not embed a second engine or a SwiftPM resource. Native owners keep book IDs,
sessions, rule configuration, persistence and layout.

| operation | input | result |
| --- | --- | --- |
| `identity` | `book` | `{name,author,key}` |
| `merge` | `books` | `{books:[representative + groupKey + candidates]}` |
| `sourceCandidates` | `books,target` | `{targetIdentity,candidates:[{book,identity,sameBook,needsConfirmation,sameSource}]}` |
| `matchChapter` | `chapters,anchor` | `{index,requiresSelection}` |
| `transform` | `title,blocks,book,source,rules,conversion` | `{title,blocks}` |
| `matchUrl` | `pattern,url` | boolean, true only when the original JavaScript match covers the complete URL |

Books use `installationId`, `bookUrl`, `name`, `author`. Both known normalized name
and author are required to group across sources. Unknown authors remain separate
per installation and book URL, independent of arrival order. Repeated source
results update that candidate in place. The returned matching key is not a
persistent book ID: enriching an author must not rename a native saved record.
Merge isolates non-object entries and candidates, retaining healthy candidates
in source order. A non-array root or a list containing only unusable candidates
fails; empty arrays and empty candidate groups remain empty. Incomplete objects
remain separate when they have no usable matching identity.

`sourceCandidates` flattens and deduplicates `books` in source order, then
selects candidates whose normalized name equals the target name. Two known
authors must also match; a missing author on either side sets
`needsConfirmation: true`. Every returned candidate has `sameBook: true`;
`sameSource` compares the installation and book URL locator with the target.
An unnamed target returns no candidates. This result proposes a source switch;
the native owner retains the saved book ID and confirms ambiguous authors.

Chapter matching first uses a unique URL, then a unique normalized title, excluding
volume headers. Chinese chapter numbers and fullwidth/punctuation differences
normalize, but duplicate or unmatched titles require explicit user selection.
Unusable entries are excluded from matching without changing the returned original
array index. Nonempty lists with no usable identities fail. There is no silent
same-index fallback.

Replacement fields follow the Reader management model: `pattern`, `replacement`,
`isRegex`, `isEnabled`, `scopeTitle`, `scopeContent`, `scope`, `excludeScope`,
`timeoutMillisecond`, `order`, `name`, `group`, and the native-owned `id`.
Empty replacement is valid. Rules execute in ascending order, preserving input
order for ties. Names, groups, IDs and other management-only members do not
participate in transformation. Regular expressions use JavaScript global replacement (including
capture substitutions); literal replacement treats `$` literally. Scope and
exclusion accept comma, semicolon or newline-separated exact source URLs or
normalized book names. Empty scope means all; exclusion wins. Disabled,
out-of-scope rules and rules without target text do not compile patterns or
consume invalid rule materials. A scope mismatch does not read `excludeScope`;
applicable rules still require usable scope and exclusion strings. Title-only
replacement preserves unused blocks verbatim; text is checked only when a content
replacement or character conversion consumes it. Consecutive text
blocks are paragraphs joined with newlines for replacement, including
cross-paragraph matches; changed text is split back into paragraphs. Images keep
their URLs, metadata and relative order unchanged and separate text runs. A rule
change can therefore change block indices; the native reader resolves or
invalidates its saved layout anchor against the changed content.

The Node owner receives the complete rule list and invokes `transform` in a single native call; each enabled rule tightens the execution thread's QuickJS interrupt deadline via `__meowRunWithDeadline` to its own declared budget (default 3000 ms), and compiled regular expressions are cached inside the program. It returns no transformed chapter until every step succeeds. JavaScript elapsed checks additionally reject late results, but are not a replacement for native interruption. After rule application, `conversion` (`none`, `simplified`, or `traditional`) runs under a 3000 ms budget in the same invocation. Other novel operations default to 3000 ms; `matchUrl` uses 2000 ms. Requests contain one of the six fixed operations. Only the operation's inputs are consumed; extra members cannot become program source or an execution entry point.

There is no independent rule-check operation or automatic management preflight.
Unusable actual input, replacement patterns or budgets return `INVALID_REQUEST`
when consumed by transformation. Timeouts remain `TIMEOUT`, cancellation remains
`CANCELLED`, and closed owners return `CLOSED`. A failed native invocation is fully
released before a new invocation recreates the program; close rejects queued
work and waits for active native resources and all admitted transforms. Native
readers publish results only while their page/session is current. These failures
do not silently discard a rule or overwrite raw content.

The fixed simplified/traditional character pairs transform display text; they do
not provide a user dictionary. Source attribution is maintained in
[third-party notices](../../LICENSES/NOTICE.md). The business contract is defined in
[the common novel contract](../../docs/common/novel/reading.md).

The search operations return exact display projections. `cleanSearch` accepts `{operation:'cleanSearch',text,rules}` and returns `{text}` after enabled rules are ordered by `position` (then input order), applied as global regular-expression or literal replacements, and trimmed; rule budgets read `timeoutMillisecond` then `timeoutMs`, defaulting to 3000 ms. `searchDisplay` accepts `{operation:'searchDisplay',query,books,sources,cleanRules,rawMode,previousPosters}` and returns `{cards,lockedPosters}`. Each card has `{displayKey,title,author,poster,badge,subtitle,sourceCount,primaryBook,candidates}`; the book fields retain the original JSON objects. Aggregated cards use a preferred source book and raw mode emits source-specific cards.


`searchDisplay` cleans the query with the supplied `cleanRules` using the same
`cleanSearch({ text, rules }, preparedRules).text` contract, then ranks cards by
strict relevance: exact title, title prefix, title containment, exact author,
author prefix/containment, ordered title subsequence, title character coverage,
then no match. Ties use relevance specificity followed by deterministic title,
author and display-key order; aggregation and `rawMode` use the same card order,
independent of source count or source order. `subtitle` is the author text; an
aggregate card with an empty primary author uses the first non-empty author in
its group, and otherwise returns an empty subtitle.

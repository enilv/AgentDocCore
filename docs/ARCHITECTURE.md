# Architecture

AgentDocCore provides a local document search and answer pipeline.

## Pipeline

```
PDF / text file
  -> extraction and chunking        (Services, Import)
  -> SQLite FTS index               (Storage)
  -> question intent rewrite        (Intelligence)
  -> ranked retrieval               (Search)
  -> grounded answer with citations (Answer)
```

`AgentDocLibrary` is the public entry point; internally,
`DocumentQuestionService` orchestrates a question end to end.
`SearchRegressionService` scores ranking changes against
a fixed case set so quality is measured, not guessed.

## Design decisions

- **DTOs, not SwiftData.** `UserDocument`, `DocumentChunk`,
  `ExpressionCandidate`, and `SavedQuestion` are plain value types and the
  pipeline's common currency. The package has no SwiftData dependency;
  `InMemoryDocumentLibrary` is the reference `ImportPublishing`
  implementation, and host apps map their own records to these DTOs.
- **Normalization below both sides.** `SearchTextNormalizer` is shared by
  Search and Intelligence so neither references the other.
- **Intelligence backend protocol.** `IntelligenceBackend` is async, with
  a streaming summary and a runtime availability check.
  `RuleBasedIntelligenceBackend` is the default and owns evidence
  admission; `FoundationModelsIntelligenceBackend` only rephrases
  admitted summaries and falls back on any failure.
- **Public facade.** `AgentDocLibrary` is the supported entry point
  (import PDF/text, ask, remove). Pipeline internals stay internal.
  One actor read snapshots stored document count (including chunkless
  PDFs), candidates and chunks. The facade checks task cancellation and
  its removal generation across suspension points. Removing a document
  invalidates pending questions even if file deletion later rolls back.
  This prevents a delayed answer from returning deleted content. A
  backend already running may finish before cancellation is observed.
  The facade's
  title and question caps are decided from a bounded prefix of
  the trimmed form (`AgentDocLibrary.boundedTrimmed`, the same
  first/last non-whitespace scalar bounds the summary validator
  uses): neither input has a size bound before its cap check, so
  trim-then-count copied and walked an oversized title or
  question whole on the way to its error. Empty, past-cap, and
  trimmed-value admission is unchanged.
- **Probes.** All eight synthetic suites run in XCTest on macOS.
  The answer-safety test checks 40 cases plus the saved conditional rinse
  question and an empty library. It injects results. SearchQualityTests
  also generates PDFs and checks import through page-bound answers.
- **Short PDF measurements.** Inspection and both chunk paths preserve
  short lines containing a label, number and unit. A bare page number
  does not pass. PDFKit reads the text layer. There is no OCR or general
  layout reconstruction.
- **Text tables.** For supported scalar questions with explicit owners,
  match the complete row key and retain the original header and row spans.
  In TSV and Markdown tables, a bare measurement can inherit its column
  unit. Known labels for power, mass, voltage, pressure and dimensions
  require compatible units. Malformed rows and duplicate headings abstain.
  This requires intact text rows in one chunk, without merged cells or OCR.
- **Action and conflict checks.** For explicit Korean rinse or dry
  method questions, check the predicate and any captured subject before
  selecting a sentence. A completed rinse modifying a drying step does
  not establish a rinse method. Conditional questions in the supported
  grammar require one distinct accepted statement across retrieved chunks.
  Equally ranked, explicit measurements with the same owner, label and
  heading but different values trigger abstention. This is limited to
  retrieved simple measurements. It does not resolve unit equivalence,
  version precedence, arbitrary qualifiers or unseen pages.
- **Identifier matching.** A labeled password value is excluded from
  model identifiers. The full statement still undergoes default-password
  and competing-model checks.
- **Bounded checkpoint reads.** Import checkpoints (`job.json`, page
  checkpoints, `deletions.json`, `diagnostics.json`) are read back after
  a kill and treated as untrusted input: `ImportJobStore` reads them
  through one size-bounded reader that refuses symlinks and non-regular
  files, with caps above anything the engine itself can write, and
  validates counters against the engine's own limits. A damaged receipt
  becomes a failed placeholder job instead of hiding healthy work.
  Page checkpoints also validate chunk self-consistency: the stored
  normalized text must equal `SearchTextNormalizer.normalize(body)`
  (search trusts the stored form, so a mismatch could match terms the
  cited body does not contain), chunk titles are byte-capped (both
  producers write 42-character prefixes), chunks only appear on pages
  with text, and only the plain-text page carries source line ranges,
  whose span must match the body's line count — decided by counting
  LF bytes (stopping past the claimed range), not by splitting a
  body that can run to the 16 MB ceiling into an array of line
  copies.
- **PDF limits on every read path.** Byte and page ceilings are not
  import-only: reprocessing a stored PDF re-checks the facade byte
  limit, and opening a stored original applies the same regular-file,
  no-symlink, size-ceiling gate as the text path before PDFKit
  parses, with the engine's ceilings (200 MB / 5,000 pages,
  `DocumentImportEngine.maxPDFBytes` / `maxPDFPages`) so
  engine-imported documents still open. An unreadable file size
  fails closed instead of skipping the check, and the copied stored
  file is re-checked after import copying. The import engine applies
  the same gate to its stored originals (`validateStoredOriginal`):
  the staging copy is validated before it becomes the original, so a
  source that grows during copying cannot land past the limit and a
  failed copy leaves no staging file; a replacement's existing
  original and a resumed job's original are bounded before
  fingerprinting reads them whole, and PDF processing re-checks
  before PDFKit parses.
- **Library/index consistency.** `InMemoryDocumentLibrary` writes the
  SQLite FTS index before mutating its in-memory dictionaries on
  register and remove, so an index failure leaves the previous
  state intact and the operation retryable; memory and index never
  disagree about whether a document exists. The engine's
  publish/index pair follows the same rule: `publish` validates the
  checkpoints into a pending publication that stays invisible (the
  previous version, if any, remains the library's document), and
  `index` commits it together with the FTS write, so a failed index
  step neither exposes an unindexed document nor strands the
  replaced version's index rows, and retrying the step commits the
  same pending copy. Registering or removing a document discards
  its pending publication.
- **FTS search survives host-library shapes.** Duplicate chunk IDs
  in the caller's chunk list keep the first occurrence instead of
  trapping, and document IDs are bound to SQLite in batches of 500
  (`SQLiteDocumentSearchIndex.documentIDBatchSize`) in both exact-ID
  verification and FTS row search, so a large library cannot exceed
  SQLite's bound-variable limit and silently fall back to in-memory
  search. Batched row search merges by `(rank, chunk_id)`, matching
  the single-statement ordering.
- **FTS binding never truncates at NUL.** SQLite text binding with
  a -1 length stops at the first NUL; the text importer rejects
  NUL, but PDF extraction can produce it. `bindText` blanks NULs in
  the bound copy so chunk text after an embedded NUL is indexed
  instead of silently hidden while exact-ID verification passes.
- **Index rows cannot outlive their document.** Rows are deleted
  by document ID, so `SQLiteDocumentSearchIndex` rejects, before
  any transaction starts, a `replaceDocument` chunk carrying a
  foreign document ID (its text would survive the document's
  removal in the index file) and any duplicated chunk ID in
  `replaceDocument`/`rebuild` (duplicate rows are invisible to
  the set-based exact-ID check); a refused write leaves the
  previous index intact. Re-indexing one chunk replaces its row
  instead of accumulating a duplicate.
- **In-memory search survives duplicate chunk IDs.** The fallback
  path applies the same first-occurrence rule as FTS: corpus
  statistics, term statistics, and scoring each deduplicate by
  chunk ID instead of trapping on a repeated key or returning the
  same citation twice.
- **Model rephrasing.** Only the rule-selected statement goes to
  Foundation Models. The raw question, adjacent sentences and citation
  metadata cannot supply numbers. The ordinary extractive summary is the
  complete selected statement. Refusal summaries retain the document
  count and omit expanded terms. Diagnostic highlights can still contain
  query text. Exact quotations,
  refusals, alternatives and detected safety or condition statements
  stay on the rules path. Both response modes use `AdmittedRephrasing`
  and `ModelSummaryValidator`. They require the same digit tokens and
  preserve the order and units of recognized measurements. A Hangul
  source uses Korean instructions and requires Hangul in the result.
  Candidates over 4,000 characters, unsupported numeric characters and
  unsafe display controls are rejected. Invalid final output or a
  session error restores the original summary. The library retains
  source IDs and citations. These checks cannot prove general semantic
  equivalence, detect every reversed relationship or verify numbers
  spelled out in words. Stream fragments can still be incomplete.
- **Expression candidates are bounded.** Candidate generation runs
  during import; its accumulator admits at most
  `ExpressionCandidateService.maxCandidateCount` (20,000) distinct
  expressions, after which known candidates still gain frequency but
  new distinct tokens and phrases are dropped. A document with
  millions of distinct tokens therefore cannot grow import memory
  beyond the bound, and a non-positive candidate limit returns none
  instead of trapping. Per chunk, the title/body normalization, the
  lowercased body for numeric patterns, and the example snippet are
  computed once and shared by the token, numeric, and phrase
  collectors; `DocumentChunk.shortBody` decides truncation from a
  bounded prefix instead of counting the whole body, so a large
  chunk cannot make candidate generation quadratic. Every generated
  candidate is at most 24 characters: token and phrase collectors
  cap theirs, and a numeric match past 24 is dropped from its match
  range before it is materialized, so a long number before a unit
  is never stored whole. A numeric match carved from a longer
  number (a digit or dot immediately before it, as in the tail of
  a six-digit amount or the fraction of `.5 mm`) is dropped too,
  because the tail is a different value than the document states.
- **Rewrite reuses stored normalization.** Expression candidates carry
  the normalized form computed at generation time; query rewrite
  matches both canonical terms and English query spellings against
  that stored form. It keeps one spelling per normalized search key,
  preferring the most frequent candidate, without re-normalizing every
  candidate in the library on every question, falling back to
  normalizing the expression only when the stored form is empty.
  A candidate whose expression or stored form passes 64 characters
  (generated candidates are at most 24) is refused from a bounded
  prefix, so a host row of any length is never scanned against every
  primary term, re-normalized whole, or appended whole to the
  expanded terms search tests against every chunk.
- **Quality reports are document-scoped.** `DocumentQualityAssessor`
  filters chunks and candidates to the report's document at entry, so
  passing the whole library cannot inflate a document's score or
  certify one with no chunks of its own; `summary` groups by document
  once instead of rescanning per document. Repeated document, chunk,
  and candidate IDs count once, first occurrence winning (the rule
  search and the FTS index apply to chunk IDs), so repeats cannot
  inflate counts, averages, or chunk density, claim extra searchable
  pages, or double-count a document in the summary average. Whether
  a chunk body is readable is a scalar scan that stops at the first
  non-whitespace scalar, not a trimmed copy of the whole
  host-supplied body per chunk, and the plain-text format check
  (`UserDocument.isPlainText`) is a bounded three-byte ASCII test
  instead of uppercasing the whole host-supplied format string on
  every report and summary; both admit exactly what the copying
  forms admitted. The report does not sort its chunks: a page set,
  an average, counts, and emptiness are all order-independent, so
  the page/ordinal ordering bought nothing.
- **Facade limits apply to the processed text.** `AgentDocLibrary`
  measures title and question limits after trimming and processes
  only the trimmed value, so whitespace padding past a limit cannot
  reach query normalization or a model backend's prompt.
  `importText` checks its byte limit before emptiness, and the
  emptiness scan copies nothing. Text content failures past those
  checks (a NUL character, an overlong line or too many lines, text
  with no readable content) also surface as `AgentDocLibraryError`
  (`invalidTextContent`, `textContentLimit`, `emptyText`) instead of
  leaking the internal `ImportFailure` a host app cannot switch on;
  storage failures keep their own descriptions. A PDF title comes
  from the filename, so it cannot fail the import the same way:
  `DocumentImportService` normalizes every payload title (import
  and reprocessing share the choke point) by collapsing whitespace
  and control runs, dropping bidirectional controls, capping at
  the facade title limit, and substituting a placeholder when
  nothing readable remains, so no blank or over-limit title is
  stored. An explicit `importText` title is display-normalized the
  same way (its length limit still measures the trimmed title),
  and one made only of bidirectional controls is rejected as
  empty instead of storing a blank-looking document. Chunk titles
  share the same display normalization
  (`DocumentImportService.displayTitle`): a plain-text chunk is
  titled by its first line with readable display text instead of
  a raw 42-character prefix that can be blank indentation or
  bidirectional controls, and a PDF chunk title drops those
  controls before its ellipsis cap. Plain-text resume accepts a
  pre-normalization checkpoint title alongside the current one,
  so an in-flight import is not stranded by the title change;
  that legacy title is found by scanning line ranges in place
  (newline matched as a scalar, so CRLF splits as the split-based
  form did), not by splitting the whole checkpoint body and
  trimming each line, and the importer's emptiness and blank-line
  tests are the same scalar scan instead of trimmed copies of a
  file that may run to the 16 MB ceiling. CR/CRLF line endings are
  normalized in one scalar scan only when a CR is present, so an
  LF-only file is not copied at all and a CR file is copied once,
  not once per replacement pass. A PDF page checkpoint's
  `hasText` verdict is the same scalar scan
  (`DocumentImportEngine.hasReadableText`) instead of trimming
  page text that may run to the 4 MB ceiling on every page.
  The import engine's job title — a filename stem, or a replaced
  document's stored title — is normalized the same way when the
  job is created and again on resume (for checkpoints written
  before the rule), and publish/index normalize it once more
  before it becomes the document, chunk, and candidate title, so
  no producer can store a blank, over-limit, or control-laden
  document title; a replacement also refreshes a stored title
  that predates the rules when the new version commits.
- **Category inference needs word boundaries.**
  `AgentDocDocumentCategory.inferred` matches Latin keywords only as
  whole words (optional plural "s", trailing model digit allowed),
  so "device"/"everyday"/"card" no longer file as vehicle through
  "ev"/"car"; Korean keywords keep substring matching, and generic
  manual words are checked after every specific category.
- **Normalization is one scalar pass.** `SearchTextNormalizer.normalize`
  lowercases, keeps ASCII letters/digits and Hangul syllables
  (U+AC00...U+D7A3), and collapses every other run to one trimmed
  space in a single pass, instead of two regular-expression
  replacements plus a trim recompiled per call. It is the only
  implementation: the plain-text adapter and the PDF import
  service call it rather than carrying private copies, so
  import-time and query-time normalization cannot drift apart.
  PDF chunk extraction likewise stops splitting a page once the
  import chunk cap is reached instead of materializing every
  chunk the page could produce and discarding the excess.
- **Model matching is a bounded manual scan.** Model terms and
  model names match only as whole tokens (neighbours in [a-z0-9]
  block; a name's `-`/`_` may be absent or written `-`, `_`, or
  whitespace), checked by a scalar scan instead of a regular
  expression compiled per chunk per term while building term
  statistics and scoring. A model with no literal character —
  empty or separators only, which the public `QueryRewritePreview`
  initializer allows — matches nothing instead of satisfying the
  model requirement through the regex empty match at trailing
  punctuation, and models past 64 characters (the rewrite produces
  at most 20) are refused rather than scanned per chunk.
- **A host-supplied preview obeys the rewrite's bounds.** Search
  cost grows with a preview's term lists (each expanded, model,
  required, and avoid term is tested against every chunk, the
  expanded terms build the FTS match query, and each expanded term
  is looked up in the attribute/primary/surface lists), so the
  public `QueryRewritePreview` initializer caps its lists at the
  bounds the rewrite itself produces (16 primary, 28 expanded, 10
  required, 8 avoid, 6 signals, 16 surface; attribute, model,
  background, and excluded terms at 16), preserving order, and
  clamps `confidencePercent` to 0...100 so the label it renders in
  every answer stays a percent. Term length is bounded the same
  way: an entry past 64 characters (generated terms stay far
  below that) is dropped whole, never truncated into a match the
  host did not ask for, decided from a bounded prefix after the
  count cap so the initializer never scans past the cap looking
  for replacements; expanded terms left empty by the drop fall
  back to the capped primary terms, as an empty list already did.
- **Regression terms must normalize to something.**
  `SearchRegressionResult` drops expected/avoid terms whose
  normalized form is empty before matching, because every string
  contains the empty string: a punctuation-only expected term
  would otherwise pass any result and a punctuation-only avoid
  term would block every top result, making the quality gate
  vacuous exactly where it is trusted. ASCII edges are bounded
  too: a digit edge cannot sit inside a longer digit run and a
  Latin-letter edge cannot sit inside a longer Latin word, so
  `350` does not pass on `1350`, `wheel` does not pass on
  `wheelchair`, and avoid `psi` does not block on `psig`, while
  number and unit glued together (`350kw`) still match both
  parts and Hangul edges stay unrestricted for attached
  particles (`공기압` in `공기압은`). The verdict
  (`matchedExpectedTerms` / `blockedTopResultTerms`) is computed
  once in `SearchRegressionResult`'s initializer from each
  result's normalized text, not rebuilt and re-normalized from
  every result's titles and body on each access by `didPass`,
  `statusSummary`, and the summary.
- **Evidence admission lowercases once.** `EvidenceRequest` checks
  facet, topic, and subject term groups against a single lowercased
  copy of the query, the chunk context, or the statement, instead
  of re-lowercasing the whole text inside every group check (the
  stored query already is that lowercased form). The verdicts are
  unchanged: ASCII terms still match in any case but not inside a
  longer word, and a default-password statement still cannot
  answer a password question.
- **Exact-evidence lookup is one pass.** `ExactEvidenceDelivery`
  collects the originals its results reference in a single pass over
  the caller's chunk list (keeping only referenced IDs, with a
  duplicate set preserving the exactly-one-original admission rule)
  instead of filtering the whole library once per result, and
  rendering groups results by chunk ID once instead of filtering
  per source. Admission semantics are unchanged: a duplicated or
  missing original invalidates the bundle, unrelated duplicates are
  ignored, and every rendered copy must match the prepared source.
  The label/owner literal test behind admission is a linear
  Knuth-Morris-Pratt scan of the phrase over the text's
  non-whitespace characters (case-insensitive, whitespace between
  characters ignored, a letter/number glued to either side rejects,
  a Korean particle after it is a boundary), not a regular
  expression built from the phrase with `\s*` between every
  character and compiled per candidate: labels, owners, and row keys
  come from chunk text, so a long or repetitive one paid a huge
  pattern compile per fact and could backtrack over repetitive
  text.
- **Stored originals and removal.** The facade checks ownership before
  touching the shared index. Concurrent removals of one ID share one
  operation. After index removal it drops the in-process ranking cache,
  invalidates pending questions and attempts to delete the last reference
  to the stored copy. If deletion fails, the facade attempts to register
  the same document and chunks again. In persistent mode it first verifies
  the original. A failed check keeps the entry out of search.

  If both deletion and reindexing fail, a separate in-memory record
  retains the ID and filename for a deletion retry. Failed PDF and TXT
  registration uses the same path when cleanup fails. These records
  participate in name disambiguation but have no published chunks,
  index hits or original-page access. A session catalog loses this retry
  state at termination even though files can remain. With opt-in storage,
  reopening checks durable records and pending markers. An interrupted
  private copy with a valid marker can return as a non-searchable entry
  for explicit removal. Refresh the document list after a failure.
  An original-source request (`OriginalTextService` /
  `OriginalPDFService` `isCurrent`) resolves its document and chunk
  IDs first-occurrence-wins, the rule `source(for:)` and search
  apply, so a repeated ID whose first copy already points at
  another stored file, body, or page retires the request instead
  of a later matching repeat keeping a stale original current.
  The text body check is byte-exact over the utf8 views (composed
  vs decomposed forms are different stored text, though equal as
  Strings) and copies neither body into `Data` to compare, in
  `isCurrent` and in the stored-file line check alike; the line
  check also joins no copy of the range, walking the stored lines
  and the expected body once with the separator bytes included.
- **Chunks describe the stored copy.** PDF import validates the
  source, copies it into stored documents, and builds the payload
  from that copy. The input can change between validation and copying.
  If extraction fails, cleanup can also fail. In persistent mode a
  remaining copy is available for a removal retry. Reopening extracts
  the PDF from checksum-verified bytes. Import and restoration share
  the same validity, lock and page-count checks.
- **Version floor.** iOS/macOS 26 and Swift 6.2 tools, aligned with Apple
  Intelligence requirements. No earlier-OS compatibility is kept; the
  Foundation Models backend is availability-gated at runtime and the
  rule-based backend is always the fallback.
- **Examples.** `Examples/QuickStart.swift` is the smallest integration;
  `Examples/QuickStartApp/` is copy-in SwiftUI source for a runnable example
  app. `scripts/build-examples.sh` extracts and type-checks the README
  step-3 Swift block, then links these sources against the local
  library for iOS Simulator and macOS. The example limits text reads to
  the allowed bytes plus one, serializes actions and clears answers on
  edits and removal. The demo tracks its sample by document ID, hides
  duplicate sample imports and enables questions only for searchable
  content. Buttons and keyboard submission share one action. A matching text-import sample runs in
  `ReadmeSamples` in the test target (with an isolated index and document cleanup); the README's package-dependency,
  `importPDF(at:)`, and backend snippets are illustrative and are not
  compiled by that test. `AgentDocLibrary` is `@MainActor`-isolated, so
  the sample assumes a main-actor context, as the README now states.

## Model integration checks

The opt-in `LiveModelTests` check calls a local language model session
directly, then tests the package backend for a warranty and a course fee.
It requires availability and nonempty model output, checks each value
and source identity, and reports direct validation and backend
summary equality separately. Equality alone cannot distinguish fallback
from an identical rephrasing. The validator compares the recognized fee and action labels
in the original and the candidate, plus ordered quantities including
Korean counters. This bounded vocabulary can reject valid paraphrases
and cannot establish semantic equivalence. Recognized prohibitions and
restrictions remain verbatim. The deterministic suite covers fallback and rejection without
a model. Simulator generation tests API behavior, not phone performance.

## Quality evaluation

### Frozen public API check

`swift test --filter FrozenOfflineTests` generates two two-page PDFs per
language from the separately authored, SHA-256 pinned `offline-v1.json`.
Each language uses a separate library and similar model IDs. PDFKit text
must equal the supplied page before scoring. The first four answerable
cases per language have one expected full page each. The other two require
refusal without a factual source. The test reports literal summary equality
and uses the same full-quotation check as SearchQualityTests for answer
content. It checks citation ID against retrieval, document UUID against
import, physical page, displayed citation and complete text against the
fixture. A missing citation fails coverage, even when wrong citations are
zero. This is a small, synthetic, rules-only set authored for this SDK.
It does not measure general accuracy, OCR, model generation or a host app.
Keep v1 unchanged and create a new version for future unseen cases.

### Search regression suites

`SearchQualityTests` reuses two public synthetic suites (113 and 16
questions), seven condition and conflict cases, 15 community questions
and six travel questions. All data
are test resources. Each run creates temporary PDFs and verifies page
processing, chunk/title membership, index count and gold evidence.
The reference importer uses PDFKit text and an in-memory publisher.
The public facade has a separate import and citation smoke test.
This benchmark does not measure scan OCR, arbitrary table layout,
model sessions or device performance. AnswerSafety injects search rows and tests a different stage.

The query loop runs with a populated index and a forced fallback. Printed
row counts expose which path supplied the results. For answerable cases,
a hit requires the expected document, page and evidence terms. Recall@5
is the proportion with a hit in the first five. MRR@5 averages reciprocal
first-hit ranks with zero for misses. Answer checks require a complete
supported statement, requested facts and any required highlight. Citation
checks bind the chunk ID, heading, full body, document and page. The
combined verdict also requires rank one, scope and correct polarity.
Refusals have a separate denominator and require no factual citation.
Showing conflicting alternatives still misses a strict refusal. Rewrite
matches and an answer run with only the gold chunk are diagnostic.

The regression test now requires all 157 strict verdicts on both paths.
It prints failures by family and variant. Guarding all measured successes
prevents an aggregate gain from hiding a regression. Fresh unseen queries
are needed to evaluate generalization. Korean colloquial phrases add
search terms. A bounded extension bonus helps rank renewal passages.
Korean service charge aliases share a vocabulary for query expansion,
evidence matching and rephrasing. A recognized fee needs a matching
label and an amount or explicit free/waived wording in a clause.
For recognized Korean free repair questions, the clause must explicitly
describe the repair as paid or free. A warranty term alone does not
establish eligibility. Recognized warranty restrictions remain verbatim.
Answer selection narrows duration and fee evidence to the requested
action or charge. English refund questions can bind a single noun before
“deposit” to the refund clause. Multi-word ownership, pronoun resolution
and arbitrary policy inference are outside this heuristic.

Rules distinguish failed engine
starts from duration requests, and explicit warnings from procedural
questions. Pressure values require a whole unit. These remain bounded
language rules.

One isolated debug run on an arm64 Mac (Swift 6.3.3) took 96.7 ms to
import the 22-page set including indexing, excluding PDF creation.
A separate index rebuild took 2.3 ms. Indexed query median/p95 were
3.81/5.82 ms, of which approximately 0.84/1.28 ms were retrieval
(elapsed minus rewrite and answer). Peak RSS across all three sets
was 148,226,048 bytes for the entire test process. Timings are
observations with shared caches, not budgets or device estimates.

## Host app integration

`AgentDocLibrary` handles importing, indexing, searching and answering.
The host app owns its UI, document selection, retention policy and user
consent. Keep a reference to the library while using it. The current
facade does not restore document records on launch. Preserve source
identifiers when displaying answers and clear stale results after removal.

## Privacy boundary

The built-in paths have no network code, accounts or analytics.
`askVerified` uses local rules. A custom backend supplied to `ask` can
receive the query and original chunks, so its data handling is part of
the host's privacy boundary. The host also owns copies of returned
answers, previews and citations. Discard these after deletion. Logical
removal does not guarantee physical erasure of SQLite or filesystem
data. The default search index file
lives under Application Support (`SearchIndex/agentdoc-search.sqlite`)
and is created without an explicit file-protection attribute, so it
relies on the app sandbox and the platform default protection class;
whether the core should request a stronger class itself is an open
decision to settle before publishing, not a settled property.

`Package.swift` declares no external dependencies. The SDK uses system
frameworks including PDFKit, SQLite3, NaturalLanguage and FoundationModels.
Import diagnostics log phase and page/chunk counts or a fixed error message.
The command-line examples print synthetic answers and evidence for developers.

The open-source tree itself is gated by `scripts/scan-secrets.sh`
(pre-commit hook and CI): no emails, absolute home paths, ad
identifiers, API keys, private keys, team/bundle IDs, signing files,
or personal fixtures may enter the tree or the history. The staged
mode scans the index blobs that will actually be committed, not
working-tree copies, and names with spaces or non-ASCII characters,
symlink targets, and uppercase forbidden extensions are scanned
rather than skipped; anything the gate cannot read fails the scan.
Renames, copies, and typechanges are staged entries like edits, so
they are listed and scanned too, and file names themselves are
pattern-scanned like content: a name is committed and published
exactly as its file is.
Binary files are rejected outright unless allowlisted by exact path
in the script, and even then their extracted printable text
(including UTF-16 decoded by stripping NUL bytes) is pattern-scanned,
so a personal fixture cannot slip in as an unscanned blob. The
forbidden-name list mirrors the secret-bearing `.gitignore` entries
(including `*.xcconfig`, `ExportOptions*.plist`, and `*secret*`),
because gitignore alone does not stop a force-add; the gate script
itself is the one exempt name. CI holds no credential longer than
checkout: the workflow token is read-only, is not persisted into
`.git/config` (`persist-credentials: false`, since no step pushes),
and the job is time-bounded, so the build and test steps that
execute repository code never run beside a stored token.

# AgentDocCore

Search local PDFs and text files on iOS and macOS. Get an answer with
source passages or an explicit refusal when evidence is insufficient.
The default engine works offline. Apple Foundation Models can optionally
rephrase a selected passage on device.

> **Developer preview** — APIs may change. Requires iOS 26 or macOS 26
> and Swift 6.2 or later. PDFKit needs a text layer. Scans without text
> require separate OCR. Search rules focus on Korean and English.
> Always check the cited passage for important decisions.

## Try it without an API key

From a checkout on macOS 26 with Xcode 26 or later:

```sh
swift run --package-path Examples/QuickStartApp --scratch-path "$PWD/.build/demo" AgentDocDemo
```

Load the bundled sample warranty and ask the pre-filled question. The demo
shows the two-year warranty with the document's lines 1–3 as evidence.
Replace the question with `냉장고 출장비는 얼마예요?` (How much is the call-out
fee?) and submit again. The sample does not state a fee, so the demo says
it cannot answer and provides no document citation.

![Actual SwiftUI demo results: two years with cited lines 1–3, and no citation for an unstated call-out fee](Examples/QuickStartApp/preview.png)

The cards render real query results against the same synthetic sample. See
[the demo walkthrough](Examples/README.md) for the Korean button labels
and how to remove the sample.

## Quick start

**1. Add the Swift package.** In Xcode, choose **File › Add Package
Dependencies…**, enter `https://github.com/enilv/AgentDocCore.git` and
choose the `main` branch. Link the `AgentDocCore` product to your target.
With Swift Package Manager, add this entry to your package dependencies.

```swift
.package(url: "https://github.com/enilv/AgentDocCore.git", branch: "main")
```

In the consuming target's dependencies, add
`.product(name: "AgentDocCore", package: "AgentDocCore")`.
For reproducible builds, pin a reviewed revision. To work offline with
a checkout, choose **Add Local** and select its package directory.

**2. Import the module.**

```swift
import AgentDocCore
```

**3. Use it.** `AgentDocLibrary` is `@MainActor`-isolated, so create and
use it from a main-actor context (a SwiftUI view or task, or an
`@MainActor` function), as this sample assumes. Import a document, then ask:

```swift
let library = AgentDocLibrary()
let document = try await library.importText(
    title: "냉장고 보증서",
    text: "이 제품의 보증 기간은 구매일로부터 2년입니다."
)

let result = try await library.askVerified("보증 기간은 몇 년인가요?")
if result.searchWarnings.contains(.indexMismatch) ||
   result.searchWarnings.contains(.indexUnavailable) {
    print("Search used the in-memory fallback.")
}
if result.searchWarnings.contains(.originalUnverified) {
    print("Some sources could not be verified.")
}
switch result.answer.evidenceDisposition {
case .factualAnswer:
    print(result.answer.summary)
    for citation in result.answer.factualCitations {
        print(citation.citation, citation.body)
    }
case .relatedOnly, .noVerifiedAnswer, .sample:
    print("No verified answer.")
    if let candidate = result.relatedCandidates.first,
       let original = try await library.inspectRelatedCandidate(candidate) {
        print("Related passage, not an answer citation:", original.documentTitle, original.location, original.passage)
    }
}

// Remove the sample when finished.
try await library.removeDocument(id: document.id)
```

The factual path intentionally withholds unsupported answers. Keep related
retrieval results separate from verified citations. The compatibility method
`ask` preserves the earlier raw summary and snippets; a `sourceChunkID`
alone does not prove an answer. Reopen a candidate with
`inspectRelatedCandidate` before displaying its original text.

Use `try await library.importPDF(at: manualURL)` with a regular PDF file.
Select the original file if a symbolic link is rejected. Importing the same
file twice creates separate documents. Use document IDs to distinguish them.

For untrusted input, check the file size before loading a TXT into a
`String`. The SDK accepts up to 16,000,000 UTF-8 bytes, 200 characters
in a title and 2,000 in a question. NULs, excessive lines or chunks and
empty content can also fail. PDFs are limited to 100,000,000 bytes and
2,000 pages. PDFKit must open the file to check page count and locks.
A scan can import without searchable text. Check `isSearchReady`.
These limits apply per import and do not bound total library memory or
guarantee a safe PDF. Use a sandbox and treat document text as untrusted.
Handle `AgentDocLibraryError` and leave a fallback for file and parser errors.


### Opt-in restoration

Choose the storage policy once at app
startup. Keep the returned instance in app state and share it across windows.

| Choice | Next launch | Files on disk |
| --- | --- | --- |
| `AgentDocLibrary()` or `init(indexURL:)` | Empty catalog, even if the same index exists | Originals and index rows can remain |
| `try await AgentDocLibrary.openPersistent()` | Restores committed imports for this host | Originals, catalog and a dedicated index |

```swift
import AgentDocCore

@MainActor
func openDocumentLibrary(keepBetweenLaunches: Bool) async throws -> AgentDocLibrary {
    if keepBetweenLaunches {
        return try await AgentDocLibrary.openPersistent()
    }
    return AgentDocLibrary()
}
```

Call `let library = try await openDocumentLibrary(keepBetweenLaunches: true)`
after the user opts in. Populate the list from `await library.documents`.
Only import on an explicit add action. Use the same `askVerified` and
`removeDocument` calls as in step 3. The [public client walkthrough](Examples/README.md#storage-across-launches)
executes the function above across three launches.

Switching modes does not migrate or erase existing files. Before disabling
retention, offer removal through the open persistent library and verify
the refreshed list. One persistent instance can be open per app at a
time. Its catalog is scoped by bundle identifier, or executable path for
an unbundled tool. Use a stable identity and an app sandbox. The identifier
is not access control.

Opening re-reads the originals, compares checksums and passage locations,
and rebuilds a dedicated SQLite index. PDF extraction uses the same bytes
that passed the checksum check. Before committing the rebuild, the SDK
streams originals again and checks the catalog for changes. A detected
mismatch rolls back the rebuild. Allow time for extraction and this extra
read. Keep external backup or restore operations separate from opening
the library. File changes and SQLite commits do not share a transaction.
While open, the persistent library keeps a checksum of each published record
in memory. A replaced record or conflicting recovery markers block citation
verification, related passage inspection and deletion for that document.
Before trusting a full-text shortlist, the SDK compares indexed titles,
passage text, page and ordinal with the current in-memory chunks in the
same SQLite read transaction. A mismatch triggers an in-memory search
for that query. This adds work proportional to the text in scope and
does not repair the database. Reopening rebuilds the persistent index.

Check `result.searchWarnings` even when `result.results` is empty.
Both `ask` and `askVerified` report a set of observations for that call.
Use `answer.evidenceDisposition` separately to decide what can be displayed.

| Warning | Suggested handling |
| --- | --- |
| `.indexMismatch` | Indexed passages disagreed with the active library. Search used memory. Reopen the persistent library to rebuild when appropriate. |
| `.indexUnavailable` | SQLite could not be used. Search used memory. Check storage access before retrying. |
| `.originalUnverified` | A shortlisted source was excluded. Check file access and whether the original changed or disappeared. |

Warnings can coexist. An empty set means no issue was observed during this
query. Files outside the shortlist may never have been opened. A normal
search with no matches needs no storage warning. Do not parse localized
answer text or infer a specific permission error from a warning.

**JSON compatibility.** Existing Swift callers can keep reading `rewrite`,
`results`, and `answer` without consuming `searchWarnings`. The SDK has no
`Codable` format for `DocumentQuestionResult` or `DocumentSearchWarning`.
If your app already saves a JSON summary, keep its existing keys. An optional
array of app-defined warning codes can distinguish older records (field
absent, status unknown) from a checked query with no warnings (`[]`).
Avoid saving questions or passages for diagnostics. See the
[consumer compatibility test](scripts/SearchWarnings.swift) for an example.

Before returning search results, persistent queries stream and checksum
each distinct shortlisted original. This adds file I/O. Unverifiable
candidates are omitted and the answer is withheld. An invalid factual
citation still throws. For questions without a named document, the SDK
can fill gaps in the first five results from the top 24 lexical hits.
It checks replacements in one bounded pass, so fewer results may remain.
These links are for navigation only. A named document never falls back
to another source.
Previously returned values are snapshots. Clear them on changes and
inspect a related passage again before showing it as current.
Document and chunk IDs survive a successful reopen. An interrupted copy
can appear as a non-searchable item for explicit removal. New persistent
imports record a checksum before copying. This adds one streaming read of
the selected PDF. If the private copy differs, rollback and removal refuse
to erase it. Replacing both the pending marker and the copy after opening
also blocks removal of a different revision. For older filename-only
markers the SDK streams the copy on open and checks it again on removal.
It cannot detect changes made before that open. If opening throws,
keep the files intact and handle the error before accepting new imports.
A changed original, incompatible extraction, damaged record or unreadable
index can prevent opening. There is no automatic repair or migration.
Handle these cases without silently switching to an empty library.

| Failure | Recovery |
| --- | --- |
| `.alreadyOpen` | Reuse the current instance or release it before reopening. |
| `.damagedRecord` | Keep the catalog intact and check for a consistent backup. |
| `.originalMismatch` | Check the stored copy and extraction compatibility before reopening. |
| `.unsafeStorage` | Stop using the instance and check paths and file ownership. |
| Cancellation or other errors | Propagate cancellation. Check file access, free space and SQLite errors before retrying. |

The named cases belong to `AgentDocPersistenceError`. File and SQLite errors
can have other types. Avoid logging raw error details from private imports.

Two hard links to an external PDF can be imported as separate documents.
Removing one document leaves both external paths intact. Keep each SDK-owned
copy independent when backing up or restoring. A hard link to a private
copy can cause removal and reopening to fail with `unsafeStorage`.

A persistent index may lack the newer receipt or alias tables. Opening
adds those tables when the existing SDK declarations match. An unfamiliar
definition under an SDK table name raises \`unsafeStorage\` before rebuilding.
Preserve the backup and use the matching SDK version to inspect it.
This check does not establish ownership of a database with identical tables.

If the main SQLite index is missing or empty but a WAL, shared-memory
or rollback journal file remains, opening throws `unsafeStorage`.
Preserve these files together. Restore the matching main file from the
same snapshot before retrying. A WAL can contain committed changes.

Check that the original directory, catalog and SQLite files are back in
place before reopening. Do not move files or swap
directories under a live library. The SDK checks directory and index identity
and rejects linked storage files. These checks cannot make a multi-file
operation atomic against concurrent external changes. A rejected deletion
can leave the document present. Refresh the list and clear stale answers.

Application Support contains the original copies, titles, IDs, checksums
and searchable text. The SDK adds no encryption or cloud sync. Platform
backup settings still apply. Review the host's backup policy before opt-in.
For a manual backup, stop all library use and preserve a consistent set
of originals, records and SQLite files including sidecars. Copying an
index alone cannot restore documents. Checksums detect accidental changes and
cannot authenticate files edited by another process. Keep the catalog,
originals and index private. No question history is saved by this feature.

### Removal and recovery

Call `try await library.removeDocument(id: document.id)` to remove a
document while its record is available. Overlapping removals of the same ID
on one library share the result, including a failure. Removing a document
invalidates pending questions with `CancellationError` even if deleting the
original subsequently fails and the record is restored. Clear displayed results and ask again
against the remaining documents.

An import can introduce conflicting evidence even when the question names
no file. A published import invalidates pending questions. A write still
in progress at a snapshot check can also cause `CancellationError`. Retry
after writes settle. A fully rolled-back import that leaves no retry entry
does not invalidate a question that resumes after rollback.

PDF extraction checks cancellation between pages, including on reopen.
Rolling back a cancelled persistent import can still take one bounded
read of the private copy to verify its identity before cleanup. A mismatched
copy is preserved. Cancellation does not undo an already committed import.

**If import or removal throws**, refresh `await library.documents` on the
same instance. In persistent mode, deletion scans indexed passage IDs
inside the write transaction. If a passage is missing, duplicated or
assigned to the wrong document, deletion throws `damagedRecord` before
removing the original. Preserve the files and close the library. A
successful reopen rebuilds the index from validated records. Confirm
the document again before retrying deletion.

- If deleting the stored file fails, the library tries to restore the document
  and index. A successful rollback restores search and citations.
  In persistent mode an unverifiable original stays listed but out of search.
  A question explicitly naming that entry can throw the verification error.
  Check the original and record together before reopening to restore search.
- If that rollback fails, or if registration fails and its copied file
  cannot be cleaned up, the library retains a non-searchable entry.
  This also applies when persistent PDF extraction is cancelled and
  file permissions prevent cleanup. Refresh the list even on cancellation. Show
  `document.detailSummary` and keep the delete action available. Do not
  assume every non-searchable document is a scan. Retry with
  `try await library.removeDocument(id: document.id)`.

After a debug build, run `sh scripts/test-removal-isolation.sh` on macOS
to exercise these failures, process interruption and reopening with synthetic
TXT and PDF files in isolated homes.
For an optional load probe, run
`AGENTDOC_LOAD_PROBE=1 sh scripts/test-removal-isolation.sh`. It generates
a synthetic 128-page illustrated PDF and repetitive TXT, then measures
`openPersistent()` and process peak resident memory on three separate
launches. The OS file cache is not flushed. The timings exclude answering
questions and do not predict performance on an iPhone.

An unknown document ID is a
no-op and leaves the index untouched, even when two libraries share an index
URL. It is not proof that an old stored original was deleted. In particular,
calling `removeDocument` with an ID from a previous in-memory library is not
a way to delete an original left by that library.

The example build type-checks the strict Swift code from step 3 directly
from this README. `Tests/AgentDocCoreTests/ReadmeSamples.swift` runs the
legacy `ask` compatibility sample against the same warranty scenario, with
an isolated index and document cleanup; it does not execute this strict
sample. Related-only inspection and navigation have separate tests in
`RelatedCandidateInspectionTests.swift` and `RelatedCandidatePreviewTests.swift`.
The package-dependency, `importPDF(at:)`, and backend snippets are
illustrative and are not compiled by the README-block type-check. A runnable
SwiftUI example app lives in
[`Examples/QuickStartApp/`](Examples/README.md).

The built-in verification path in `askVerified` bypasses custom backends.
With `ask`, an available custom backend can receive the question, document
identifiers and original text chunks in scope, including passages outside
the displayed results. Review that backend's data handling before use.

The default intelligence backend is rule-based and needs no model. Pass
`FoundationModelsIntelligenceBackend()` to `AgentDocLibrary` to let Apple
Intelligence rephrase an eligible, rule-selected statement on device.
The original question and surrounding paragraphs stay outside the model
prompt. Exact quotations and detected safety instructions keep their
original wording. Validation or model failure returns the rule-based
answer. Checks include common units and selected labels such as tuition,
materials and deposits. They cannot guarantee that all meaning is preserved.

## Requirements

AgentDocCore targets the Apple Intelligence generation of Apple platforms and
does not support earlier OS versions:

- iOS 26 / macOS 26 or later; Windows is not supported
- Xcode 26 or later, Swift 6.2 tools (`swift-tools-version: 6.2`, required for
  the iOS/macOS 26 platform declarations)
- Apple Intelligence is optional at runtime: the rule-based backend is the
  default, and the Foundation Models backend checks availability and falls
  back when the model is unavailable

## The package

`AgentDocCore` covers the parts of local document Q&A that usually go wrong:

- **Import** — PDF and plain-text extraction, chunking, resumable import jobs
  with source fingerprinting (`DocumentImportEngine`, `DocumentImportService`,
  `PlainTextImportAdapter`)
- **Index** — SQLite FTS full-text index over document chunks
  (`SQLiteDocumentSearchIndex`)
- **Search** — query normalization, ranking, and specification-aware scoring
  (`DocumentSearchService`)
- **Intent rewrite** — rule-based rewriting of natural-language questions into
  search intents, with expression candidates (`QuestionIntentRewriteService`,
  `ExpressionCandidateService`)
- **Grounded answers** — answers composed only from retrieved passages, with
  citations and an explicit "not found in your documents" path
  (`GroundedAnswerService`)
- **Quality** — document extraction quality assessment
  (`DocumentQualityAssessment`)
- **Regression harness** — search-quality regression scoring so ranking changes
  are measured, not guessed (`SearchRegressionService`)

## Quality numbers

Historical regression results below describe the earlier search suite.
They do not measure the current SDK on unseen documents.

Run `swift test --filter SearchQualityTests/testSyntheticBaseline` to
generate PDFs and measure each path independently. The first local
measurement on macOS (Swift 6.3.3, debug) gave identical scores with a
populated SQLite index and a forced in-memory fallback.

| Synthetic set | Top 1 | Recall@5 | MRR@5 | Correct answer | Citation | Strict refusal | All checks |
| --- | --- | --- | --- | --- | --- | --- | --- |
| Existing manuals and policies | 99/99 | 99/99 | 1.00 | 94/99 | 97/99 | 14/14 | 108/113 |
| Existing specifications | 12/12 | 12/12 | 1.00 | 11/12 | 11/12 | 4/4 | 15/16 |
| New conditions and conflicts | 3/3 | 3/3 | 1.00 | 3/3 | 3/3 | 1/4 | 4/7 |

After the answer-selection fixes, both paths passed **113/113, 16/16
and 7/7**, including all 22 strict refusals. All 114 answerable questions
had a correct first result, answer and citation per path. Expected rewrite
terms matched 112/114.

We then introduced five more synthetic PDFs in two rounds. Library,
workshop and recording studio questions initially passed 4/15 per path
(7/12 first hits, 1/3 refusals). After that round, lodging and park
questions initially passed 4/6 (4/4 first hits, 1/2 refusals). One failure
cited a kayak refund policy for a tent deposit despite finding the right
page first. Both rounds now pass on each path. Across all **157 regression
questions**, 130 have correct first hits, answers and citations, and 27
require refusal. These are post-fix scores on known examples.

The sets are small and synthetic. All scores are per path. Each answerable
question has one gold page. A first-place hit can still yield a wrong
answer. See the [method and limits](docs/ARCHITECTURE.md#quality-evaluation)
for denominators, timing and the distinction between quality and regression.

## Repository layout

| Path | Contents |
| --- | --- |
| `Sources/AgentDocCore/` | The library: Answer, Intelligence, Search, SearchTesting, Storage, Services, Import, Models, Quality, Text |
| `Tests/AgentDocCoreTests/` | XCTest target, including `ReadmeSamples` and the converted probe suites |
| `Examples/` | QuickStart code and a runnable SwiftUI example app |
| `docs/` | Architecture, privacy and evaluation notes |

## Documentation

- [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) — pipeline, design decisions,
  privacy boundary
- [Examples/README.md](Examples/README.md) — running the example app

## Running the tests

```
swift test
```

The default suite works without a model. On an available on-device
runtime, opt into live warranty and course fee checks. Replace the simulator
name with an installed destination.

```sh
swift test -Xswiftc -DAGENTDOC_LIVE_MODEL
xcodebuild test -scheme AgentDocCore \
  -destination 'platform=iOS Simulator,name=iPhone Air' \
  -derivedDataPath .build/AgentDocSimulator -parallel-testing-enabled NO \
  'OTHER_SWIFT_FLAGS=$(inherited) -DAGENTDOC_LIVE_MODEL'
```

The live test requires successful direct generation. It separately checks
the backend's answer and citation, and reports whether the summary equals
the rule-based result. A successful fallback alone cannot pass the direct
generation check. Model outputs can vary across runs.

## Contributing

Bug reports and search-quality cases are especially welcome — a question, the
document passage that should have been found, and what was returned instead.
Please read [CONTRIBUTING.md](CONTRIBUTING.md) and the
[Code of Conduct](CODE_OF_CONDUCT.md). To report a security issue, see
[SECURITY.md](SECURITY.md).

## License

[MIT](LICENSE)

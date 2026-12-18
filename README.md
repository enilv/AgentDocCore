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

let result = try await library.ask("보증 기간은 몇 년인가요?")
print(result.answer.summary)
for snippet in result.answer.snippets {
    if snippet.sourceChunkID != nil { print(snippet.citation, snippet.body) }
}

// Remove the sample when finished.
try await library.removeDocument(id: document.id)
```

Use `answer.state` to distinguish a grounded answer from a refusal.
For a refusal, search diagnostics may contain the question or expanded
terms. Show `answer.summary` to the reader and treat only snippets with a
`sourceChunkID` as document citations.

PDFs work the same way: `try await library.importPDF(at: manualURL)`.

Input limits are enforced before extraction or search starts, and invalid
input throws `AgentDocLibraryError` (see `AgentDocLibraryLimits`): PDFs up to
100 MB and 2,000 pages (locked or unreadable PDFs are rejected), text up to
16 MB, titles up to 200 characters, and questions up to 2,000 characters.
Empty titles, text, and questions are rejected.

The facade holds document records in memory. It does not restore a
library across launches. Stored originals and the search index are files.
Call `try await library.removeDocument(id: document.id)` to remove a
document while its record is available. Removal cancels pending questions
with `CancellationError`. Clear displayed results and ask again against
the remaining documents.
The example build type-checks the Swift code from step 3 directly from
this README. A matching sample runs in the package tests
(`Tests/AgentDocCoreTests/ReadmeSamples.swift`, with an isolated index
and document cleanup).
The package-dependency, `importPDF(at:)`, and backend snippets are
illustrative and are not compiled by that test. A runnable SwiftUI example app lives in
[`Examples/QuickStartApp/`](Examples/README.md).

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

- iOS 26 / macOS 26 or later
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

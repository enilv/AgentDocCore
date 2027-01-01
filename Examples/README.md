# Examples

Two ways to try AgentDocCore:

## QuickStart.swift — smallest integration

`QuickStart.swift` imports a PDF, asks a question, and prints the grounded
answer with citations only when the original text supports it. Otherwise
it prints "Answer withheld" and checks the first related passage against
the original before printing it. If the source is no longer available,
the demo asks you to check the document and search again. Search warnings
are displayed separately from the answer. Use synthetic inputs for this
console example because it prints document text.

1. Add AgentDocCore as a Swift package dependency using the revision that includes this example.
2. Copy `QuickStart.swift` into your app target (iOS/macOS 26+).
3. Call `runQuickStart(manualURL:)` with a regular warranty PDF file that
   has a text layer. Select the file itself if a symbolic link is rejected.
   The demo asks about the warranty period. With an image-only scan, it
   tells you to run OCR and retry with a selectable-text PDF instead of
   suggesting different search terms. A successful run removes the imported
   copy and leaves your input PDF in place. If a question throws, cleanup
   is best effort. For real imports, retain the library to handle
   [removal failures](../README.md#removal-and-recovery).

## Storage across launches

The SwiftUI demo and `runQuickStart` use a session catalog. Closing a window
is not a deletion request. Remove imported copies before releasing that
library. For a host that offers retention, see the [opt-in recipe](../README.md#opt-in-restoration).
Use one shared library across windows. Opening per view can cause `.alreadyOpen`.

Run `sh scripts/test-quick-start.sh` from this local checkout on macOS 26.
The terminal client compiles the exact storage function from the README,
uses only public SDK APIs, and runs three processes in the same temporary
home. It uses a synthetic warranty and no personal files.

1. **Save** — open the persistent library, handle a second opener, import
   one TXT and verify the two-year answer.
2. **Restore** — verify the session catalog is empty. Reopen the persistent
   library without importing again. Compare the document ID, cited chunk ID
   and source text, then remove the document.
3. **Confirm removal** — reopen and check that the document, search matches
   and citations are gone.

The walkthrough keeps its expected IDs in the isolated test directory.
Your app can list restored records with `await library.documents`. If the
persistent open fails, show a recovery action and preserve the files.
Do not reimport blindly or log source excerpts in a production app.

## QuickStartApp — runnable SwiftUI example

`QuickStartApp/` is a minimal app: import a PDF or text file (or load the
built-in sample warranty), ask a question, and see the answer with its cited
evidence.

From the repository root on macOS 26, with Xcode 26 selected:

```sh
swift run --package-path Examples/QuickStartApp --scratch-path "$PWD/.build/demo" AgentDocDemo
```

No project creation, API key, or personal document is required. For iOS,
create a SwiftUI app in Xcode, add the library as a package dependency, and
copy only `QuickStartApp.swift` and `ContentView.swift` into the app target.

1. Run. Tap "샘플 보증서 불러오기", then "근거와 함께 답하기".
   The sample answer should show two years and cite lines 1–3.
2. Choose "샘플 질문 선택" and select the call-out fee question.
   Press Return or tap the answer button. The warranty contains no fee,
   so the app should show "근거 부족" without a citation. Expand
   "관련 원문 보기 · 답변 근거 아님" to inspect the search matches.
   Expand "저장된 원문과 대조" to reopen the passage at its stored location.
   A match confirms that passage only. It does not establish a fee or imply
   that service is free. If the source cannot be checked, the app leaves the
   answer withheld.
   "관련 문단 없음" means the search returned no passage. Editing the
   question clears the previous answer.
3. Tap "삭제" and confirm to remove the imported copy and clear the
   answer. Use synthetic documents. This example keeps its catalog in
   memory, so remove imports before closing the app. If import or removal
   fails, check the refreshed list for a retained copy. A message starting
   with “검색할 수 없는 사본” means cleanup failed. Use “삭제” again after
   resolving the storage issue. OCR cannot fix a storage failure.

The default path uses `askVerified` and needs no model. The optional Apple
toggle uses `ask(_:using:)` with the on-device backend for eligible rephrasing.
Both displays require `.factualAnswer` and use only `factualCitations`.
The two API paths can return different coverage.

From the package root, run `sh scripts/build-examples.sh` to build the
package and link the SwiftUI entry point and QuickStart function for
iOS Simulator and macOS. This checks both executables without generating
an Xcode project. For interactive use, run the standalone demo as shown above.

### Try a source restriction with two files

Create two UTF-8 plain-text files with these names and contents. These
are fictional records; nothing personal is needed.

| Filename | Contents |
| --- | --- |
| `Quartz Manual.txt` | The warranty duration for Quartz R2 is 7 years. |
| `Regional Notes.txt` | Office telephone extension 311. |

Import both with **PDF 또는 TXT 가져오기**, leave Apple model rephrasing off,
and compare the following questions in the same library:

1. `According to "Quartz Manual.txt", what is the warranty duration for Quartz R2?`
   Expected: **7 years**, with a quotation from Quartz Manual.
2. `According to "Regional Notes.txt", what is the warranty duration for Quartz R2?`
   Expected: **관련 문단 없음** and a message that the specified file
   provides no evidence, with no citation. The manual still contains the answer, but it is outside
   the requested source.

3. Try `Quarts Manual.txt` instead. The app reports an unmatched name.
   Correct the spelling and ask again to recover the cited answer.

The filename is part of the question, not a search keyword to remove.
This checks whether a named original supports one answer; it is not a
comparison across manuals or a measure of general answer accuracy. You can
also run both outcomes without opening the app: they are step 5 of
`sh scripts/test-quick-start.sh`.

### Offline PDF walkthrough

From the checkout root on macOS, run `sh scripts/test-quick-start.sh`.
The first run includes the Swift build. For a presentation, build ahead of time.

1. **Scan · 스캔** — The image contains visible words but no text layer.
   글자를 선택할 수 있는 PDF로 다시 저장하세요. 자동 OCR은 실행하지 않습니다.
2. **Answer · 근거 확인** — Read the same sentence as PDF text.
   보증 기간 2년과 `warranty-text · p.1`을 원문과 대조합니다.
3. **Ambiguity · 답변 보류** — Two candidates disagree on the warranty.
   냉장고와 세탁기 보증서가 함께 검색되어도 하나를 골라 답하지 않습니다.
4. **Retry · 원본 지정** — Ask `“세탁기 보증서.pdf”에서 보증 기간은 몇 년인가요?`.
   따옴표로 파일을 지정하면 세탁기 보증서 1쪽에서 3년을 확인합니다.

The script verifies all four source files are unchanged before its temporary
directory is cleaned up. It also checks that no imported copies remain.

The terminal example prints the original's title, page number and a quote;
it does not open a document viewer. The SwiftUI demo likewise shows citations
as text, not links. Its separate **PDF 표의 셀 확인** button opens an imported
text-layer PDF for manual inspection; use the cited physical page number to
navigate there. A page reference alone does not verify a table value.

# Examples

Two ways to try AgentDocCore:

## QuickStart.swift — smallest integration

`QuickStart.swift` imports a PDF, asks a question, and prints the grounded
answer with citations.

1. Add AgentDocCore as a Swift Package dependency.
2. Copy `QuickStart.swift` into your app target (iOS/macOS 26+).
3. Call `runQuickStart(manualURL:)` with a warranty PDF that has a text layer.
   The demo asks about the warranty period. With an image-only scan, it
   tells you to run OCR and retry with a selectable-text PDF instead of
   suggesting different search terms. The demo removes its imported copy
   at the end and leaves your input PDF in place.

## QuickStartApp — runnable SwiftUI example

`QuickStartApp/` is a minimal app: import a PDF or text file (or load the
built-in sample warranty), ask a question, and see the answer with its cited
evidence.

1. In Xcode, create a new App project (SwiftUI, iOS 26 or macOS 26).
2. Add AgentDocCore as a package dependency
   (**File › Add Package Dependencies…**).
3. Replace the template's `*App.swift` and `ContentView.swift` with the two
   files in `QuickStartApp/`.
4. Run. Tap "샘플 보증서 불러오기", then "근거와 함께 답하기".
   The sample answer should show two years and cite lines 1–3.
5. Tap "삭제" and confirm to remove the imported copy and clear the
   answer. Use synthetic documents. This example keeps its catalog in
   memory, so remove imports before closing the app.

The default backend is rule-based and needs no model. Pass
`FoundationModelsIntelligenceBackend()` to `AgentDocLibrary` to let Apple
Intelligence rephrase admitted answers when it is available; evidence
admission always stays with the rule-based path.

From the package root, run `sh scripts/build-examples.sh` to build the
package and link the SwiftUI entry point and QuickStart function for
iOS Simulator and macOS. This checks both executables without generating
an Xcode project. For an installable app and interactive use, follow
the steps above.

// QuickStart example — copy into an iOS/macOS 26 app target that depends
// on AgentDocCore. It imports a PDF, asks a question, and prints the
// grounded answer with citations. Nothing leaves the device.

import AgentDocCore
import Foundation

@MainActor
func runQuickStart(manualURL: URL) async throws {
    // Rule-based backend by default. To let Apple Intelligence rephrase
    // admitted answers when available:
    //   AgentDocLibrary(backend: FoundationModelsIntelligenceBackend())
    let library = AgentDocLibrary()

    let document = try await library.importPDF(at: manualURL)
    print("Imported:", document.title, "pages:", document.pageCount)

    // Plain text works too:
    // try await library.importText(title: "메모", text: "보증 기간은 2년입니다.")

    let result = try await library.ask("보증 기간은 몇 년인가요?")
    print("State:", result.answer.state.rawValue)
    print("Answer:", result.answer.summary)
    for snippet in result.answer.snippets where snippet.sourceChunkID != nil {
        print("Evidence:", snippet.citation)
        print(snippet.body)
    }
}

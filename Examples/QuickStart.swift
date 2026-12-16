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

    if !document.hasSearchableText {
        print("검색할 수 있는 텍스트가 없습니다. 질문을 바꿔도 이 PDF에서는 답을 찾을 수 없습니다.")
        print("다음 단계: OCR로 텍스트를 선택할 수 있게 저장한 PDF로 다시 실행하세요.")
    } else {
        do {
            let result = try await library.ask("보증 기간은 몇 년인가요?")
            print("State:", result.answer.state.rawValue)
            print("Answer:", result.answer.summary)
            for snippet in result.answer.snippets where snippet.sourceChunkID != nil {
                print("Evidence:", snippet.citation)
                print(snippet.body)
            }
        } catch {
            // Clean up the imported copy without masking the original error.
            try? await library.removeDocument(id: document.id)
            throw error
        }
    }

    // The demo catalog lives only for this run. Remove its imported copy,
    // not the input file, before giving up the document's in-memory ID.
    try await library.removeDocument(id: document.id)
}

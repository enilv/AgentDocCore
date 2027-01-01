// QuickStart example — copy into an iOS/macOS 26 app target that depends
// on this local AgentDocCore checkout. It imports a PDF, asks a question, and prints the
// grounded answer with citations. Nothing leaves the device.

import AgentDocCore
import Foundation

@MainActor
func runQuickStart(manualURL: URL) async throws {
    // askVerified uses the built-in proof path, without a model.
    let library = AgentDocLibrary()

    let document = try await library.importPDF(at: manualURL)
    print("Imported:", document.title, "pages:", document.pageCount)

    if !document.hasSearchableText {
        print("검색할 수 있는 텍스트가 없습니다. 질문을 바꿔도 이 PDF에서는 답을 찾을 수 없습니다.")
        print("다음 단계: OCR로 텍스트를 선택할 수 있게 저장한 PDF로 다시 실행하세요.")
    } else {
        do {
            let question = "보증 기간은 몇 년인가요?"
            print("Question:", question)
            let result = try await library.askVerified(question)
            try await printQuickStartResult(result, in: library)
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

// For synthetic demos only. Avoid logging private document text in an app.
@MainActor
func printQuickStartResult(_ result: DocumentQuestionResult, in library: AgentDocLibrary) async throws {
    let warnings = result.searchWarnings
    if warnings.contains(.indexMismatch) || warnings.contains(.indexUnavailable) {
        print("색인을 사용할 수 없어 메모리에서 검색했습니다. 저장소 상태를 확인하세요.")
    }
    if warnings.contains(.originalUnverified) {
        print("원본을 확인하지 못한 문서는 검색에서 제외했습니다. 파일과 접근 권한을 확인하세요.")
    }
    if result.answer.evidenceDisposition == .factualAnswer {
        print("Answer:", result.answer.summary)
        for snippet in result.answer.factualCitations {
            print("Evidence:", snippet.citation)
            print(snippet.body)
        }
        return
    }
    print("Answer withheld · 0 citations")
    guard let candidate = result.relatedCandidates.first else {
        if !warnings.contains(.originalUnverified) {
            print("관련 문단도 없습니다. 문서나 검색어를 확인하세요.")
        }
        return
    }
    guard let source = try await library.inspectRelatedCandidate(candidate) else {
        print("관련 문단의 원본을 확인할 수 없습니다. 문서를 확인한 뒤 다시 검색하세요.")
        return
    }
    print("Related passage only:", candidate.result.citation)
    print(source.passage)
}

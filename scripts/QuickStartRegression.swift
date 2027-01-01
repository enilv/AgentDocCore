import AgentDocCore
import CoreGraphics
import CoreText
import Foundation

/// Exercise offline import, ambiguity and source selection through the public API.
@main
struct QuickStartRegression {
    private enum CheckFailure: Error { case ambiguousSources, namedSource, englishBoundary, storage, lock }

    @MainActor
    static func main() async {
        do { try await run() }
        catch {
            FileHandle.standardError.write(Data("Quick Start failed: \(error)\n".utf8))
            exit(1)
        }
    }

    @MainActor
    private static func run() async throws {
        let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let home = directory.appendingPathComponent("home", isDirectory: true).resolvingSymlinksInPath()
        guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first,
              support.resolvingSymlinksInPath().path.hasPrefix(home.path + "/") else {
            // The test must never write to the user's regular application support.
            throw CocoaError(.fileWriteNoPermission)
        }
        let storage = support.appendingPathComponent("ImportedDocuments", isDirectory: true)
        try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: true)

        if CommandLine.arguments.count == 3 {
            try await checkStorage(phase: CommandLine.arguments[2], directory: directory)
            return
        }

        for searchable in [false, true] {
            let input = directory.appendingPathComponent(searchable ? "warranty-text.pdf" : "warranty-scan.pdf")
            print(searchable ? "\n[2] Text PDF · 검색 가능한 PDF" : "[1] Scan · 텍스트 레이어 없음")
            print("Input: \(input.lastPathComponent)")
            try makePDF(at: input, text: searchable ? "이 제품의 보증 기간은 구매일로부터 2년입니다." : nil)
            let original = try Data(contentsOf: input)

            try await runQuickStart(manualURL: input)

            guard try Data(contentsOf: input) == original,
                  try FileManager.default.contentsOfDirectory(atPath: storage.path).isEmpty else {
                throw CocoaError(.fileWriteUnknown)
            }
        }
        try await compareSources(in: directory)
        guard try FileManager.default.contentsOfDirectory(atPath: storage.path).isEmpty else {
            throw CocoaError(.fileWriteUnknown)
        }
        print("All four PDFs preserved during the run; no imported copies left.")
        try await compareEnglishTextSources(in: directory)
    }

    // The script compiles openDocumentLibrary directly from the README.
    // Only IDs cross the process boundary in this consumer test.
    @MainActor
    private static func checkStorage(phase: String, directory: URL) async throws {
        let session = try await openDocumentLibrary(keepBetweenLaunches: false)
        guard await session.documents.isEmpty else { throw CheckFailure.storage }
        let library = try await openDocumentLibrary(keepBetweenLaunches: true)
        let existing = await library.documents
        let ids = directory.appendingPathComponent("citation-ids.json")
        let question = "보증 기간은 몇 년인가요?"
        switch phase {
        case "save":
            guard existing.isEmpty else { throw CheckFailure.storage }
            do {
                _ = try await openDocumentLibrary(keepBetweenLaunches: true)
                throw CheckFailure.lock
            } catch let error as AgentDocPersistenceError {
                guard case .alreadyOpen = error else { throw CheckFailure.lock }
                let message = error.localizedDescription
                guard message.contains("이미 열려") else { throw CheckFailure.lock }
                print("Second opener:", message)
            }
            let doc = try await library.importText(title: "냉장고 보증서", text: "이 제품의 보증 기간은 구매일로부터 2년입니다.")
            let result = try await library.askVerified(question)
            guard let chunk = result.answer.factualCitations.first?.sourceChunkID,
                  result.answer.summary.contains("2년") else { throw CheckFailure.storage }
            try JSONEncoder().encode([doc.id, chunk]).write(to: ids)
            print("Saved one warranty and verified the cited answer.")
        case "restore":
            let expected = try JSONDecoder().decode([UUID].self, from: Data(contentsOf: ids))
            let result = try await library.askVerified(question)
            guard existing.count == 1, let doc = existing.first,
                  let citation = result.answer.factualCitations.first, let chunk = citation.sourceChunkID,
                  [doc.id, chunk] == expected, result.answer.summary.contains("2년"),
                  citation.body.contains("2년"), citation.citation.contains(doc.title)
            else { throw CheckFailure.storage }
            print("Restored without reimport:", citation.citation)
            try await library.removeDocument(id: doc.id)
        case "empty":
            let result = try await library.askVerified(question)
            guard existing.isEmpty, result.results.isEmpty, result.answer.factualCitations.isEmpty
            else { throw CheckFailure.storage }
            print("Reopened after removal: no documents, matches or citations.")
        default:
            throw CheckFailure.storage
        }
    }

    @MainActor
    private static func compareSources(in directory: URL) async throws {
        let library = AgentDocLibrary(indexURL: directory.appendingPathComponent("comparison.sqlite"))
        let prompt = "보증 기간은 몇 년인가요?"
        let first = directory.appendingPathComponent("냉장고 보증서.pdf")
        let second = directory.appendingPathComponent("세탁기 보증서.pdf")
        let terms = ["이 제품의 보증 기간은 구매일로부터 2년입니다.", "이 제품의 보증 기간은 구매일로부터 3년입니다."]
        try makePDF(at: first, text: terms[0])
        try makePDF(at: second, text: terms[1])
        let originals = try [first, second].map { try Data(contentsOf: $0) }
        let fridge = try await library.importPDF(at: first)
        let washer = try await library.importPDF(at: second)

        print("\n[3] Two PDFs · 문서가 서로 다를 때")
        print("냉장고 보증서.pdf + 세탁기 보증서.pdf → \(prompt)")
        let ambiguous = try await library.askVerified(prompt)
        guard ambiguous.answer.state == .insufficientEvidence,
              ambiguous.answer.sourceCount == 0,
              ambiguous.answer.snippets.allSatisfy({ $0.sourceChunkID == nil }),
              !ambiguous.answer.summary.contains("2년"), !ambiguous.answer.summary.contains("3년"),
              Set(ambiguous.results.map(\.chunk.documentID)) == [fridge.id, washer.id] else {
            throw CheckFailure.ambiguousSources
        }
        print("Candidates: 2 documents · Answer withheld · 0 citations")
        print(ambiguous.answer.summary)

        print("\n[4] Name the source · 문서를 지정해 다시 질문")
        let query = "“세탁기 보증서.pdf”에서 " + prompt
        print(query)
        let retry = try await library.askVerified(query)
        guard retry.answer.state == .grounded, retry.answer.summary == terms[1],
              retry.answer.sourceCount == 1, retry.answer.factualCitations.count == 1,
              let source = retry.answer.factualCitations.first, source.body == terms[1],
              let hit = retry.results.first, hit.chunk.documentID == washer.id,
              source.sourceChunkID == hit.chunk.id, hit.chunk.pageNumber == 1,
              source.citation == "세탁기 보증서 · p.1" else {
            throw CheckFailure.namedSource
        }
        print("Answer: \(retry.answer.summary)")
        print("Evidence: \(source.citation.precomposedStringWithCanonicalMapping)")
        try await library.removeDocument(id: fridge.id)
        try await library.removeDocument(id: washer.id)
        guard try [first, second].map({ try Data(contentsOf: $0) }) == originals else {
            throw CocoaError(.fileWriteUnknown)
        }
    }

    @MainActor
    private static func compareEnglishTextSources(in directory: URL) async throws {
        let library = AgentDocLibrary(indexURL: directory.appendingPathComponent("english-comparison.sqlite"))
        let sentence = "The warranty duration for Quartz R2 is 7 years."
        let manual = try await library.importText(title: "Quartz Manual", text: sentence)
        let notes = try await library.importText(title: "Regional Notes", text: "Office telephone extension 311.")
        let question = "what is the warranty duration for Quartz R2?"
        let allowed = try await library.askVerified("According to \"Quartz Manual.txt\", " + question).answer
        let withheld = try await library.askVerified("According to \"Regional Notes.txt\", " + question).answer

        guard allowed.state == .grounded, allowed.summary == sentence,
              allowed.sourceCount == 1, allowed.factualCitations.count == 1,
              let source = allowed.factualCitations.first, source.body == sentence,
              source.sourceChunkID != nil, source.citation.hasPrefix("Quartz Manual"),
              withheld.state == .insufficientEvidence, withheld.sourceCount == 0,
              withheld.factualCitations.isEmpty,
              !withheld.summary.contains("7 years") else {
            throw CheckFailure.englishBoundary
        }
        print("\n[5] English TXT · Scope to the named source")
        print("Quartz Manual: \(allowed.summary)")
        print("Regional Notes: Answer withheld · 0 citations")
        let related = try await library.askVerified("Does the Quartz R2 warranty cover shipping?")
        guard related.relatedCandidates.first?.result.chunk.documentID == manual.id,
              related.answer.factualCitations.isEmpty else { throw CheckFailure.englishBoundary }
        try await printQuickStartResult(related, in: library)
        try await library.removeDocument(id: manual.id)
        // A delayed presentation must not print the cached excerpt after removal.
        try await printQuickStartResult(related, in: library)
        try await library.removeDocument(id: notes.id)
    }

    private static func makePDF(at url: URL, text: String?) throws {
        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        guard let context = CGContext(url as CFURL, mediaBox: &box, nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        context.beginPDFPage(nil)
        if let text {
            let font = CTFontCreateWithName("AppleSDGothicNeo-Regular" as CFString, 20, nil)
            let warranty = NSAttributedString(
                string: text,
                attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font]
            )
            context.textPosition = CGPoint(x: 36, y: 640)
            CTLineDraw(CTLineCreateWithAttributedString(warranty), context)
        } else {
            // Rasterize the same readable sentence without embedding PDF text.
            guard let bitmap = CGContext(data: nil, width: 1224, height: 1584,
                bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue) else { throw CocoaError(.fileWriteUnknown) }
            bitmap.scaleBy(x: 2, y: 2)
            bitmap.setFillColor(gray: 1, alpha: 1)
            bitmap.fill(box)
            bitmap.setFillColor(gray: 0, alpha: 1)
            bitmap.textPosition = CGPoint(x: 36, y: 640)
            let line = NSAttributedString(string: "이 제품의 보증 기간은 구매일로부터 2년입니다.",
                attributes: [NSAttributedString.Key(kCTFontAttributeName as String):
                    CTFontCreateWithName("AppleSDGothicNeo-Regular" as CFString, 20, nil)])
            CTLineDraw(CTLineCreateWithAttributedString(line), bitmap)
            guard let image = bitmap.makeImage() else { throw CocoaError(.fileWriteUnknown) }
            context.draw(image, in: box)
        }
        context.endPDFPage()
        context.closePDF()
    }
}

import AgentDocCore
import CoreGraphics
import CoreText
import CryptoKit
import PDFKit
import XCTest

final class FrozenOfflineTests: XCTestCase {
    struct Suite: Decodable {
        struct File: Decodable { let name: String; let pages: [String] }
        struct Question: Decodable { let query: String; let gold: String? }
        let language: String
        let files: [File]
        let questions: [Question]
    }

    @MainActor
    func testFrozenPDFs() async throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "offline-v1", withExtension: "json", subdirectory: "Fixtures"))
        let data = try Data(contentsOf: url)
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(digest, "1b9df46634b24b16861822d2839d1c640b5ada4c5d07aca568ababdeb215b396")
        for suite in try JSONDecoder().decode([Suite].self, from: data) {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: root) }
            let library = AgentDocLibrary(indexURL: root.appendingPathComponent("index.sqlite"))
            var documents = [String: UUID]()
            var pages = [String: String]()
            for file in suite.files {
                let url = root.appendingPathComponent(file.name + ".pdf")
                var box = CGRect(x: 0, y: 0, width: 612, height: 792)
                let context = try XCTUnwrap(CGContext(url as CFURL, mediaBox: &box, nil))
                for text in file.pages {
                    context.beginPDFPage(nil)
                    let font = CTFontCreateWithName((suite.language == "ko" ? "AppleSDGothicNeo-Regular" : "Helvetica") as CFString, 15, nil)
                    let line = NSAttributedString(string: text, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font])
                    context.textPosition = CGPoint(x: 30, y: 680)
                    CTLineDraw(CTLineCreateWithAttributedString(line), context)
                    context.endPDFPage()
                }
                context.closePDF()
                let pdf = try XCTUnwrap(PDFDocument(url: url))
                for (i, text) in file.pages.enumerated() {
                    XCTAssertEqual(pdf.page(at: i)?.string?.trimmingCharacters(in: .whitespacesAndNewlines), text)
                    pages["\(file.name):\(i+1)"] = text
                }
                let doc = try await library.importPDF(at: url)
                documents[file.name] = doc.id
                XCTAssertTrue(doc.hasSearchableText)
            }
            var literal = 0, top = 0, recall = 0, correct = 0, cited = 0, wrong = 0, refused = 0
            for q in suite.questions {
                let result = try await library.ask(q.query)
                let answer = result.answer
                let refs = answer.snippets.filter { $0.sourceChunkID != nil }
                let candidates = result.results.map(\.chunk)
                func matches(_ chunk: DocumentChunk) -> Bool {
                    let key = "\(chunk.documentTitle):\(chunk.pageNumber)"
                    return key == q.gold && documents[chunk.documentTitle] == chunk.documentID && pages[key] == chunk.body
                }
                let invalid = refs.filter { ref in
                    !candidates.contains { matches($0) && $0.id == ref.sourceChunkID && ref.body == $0.body
                        && ref.citation == "\($0.documentTitle) · p.\($0.pageNumber)" }
                }
                wrong += invalid.count
                if let key = q.gold {
                    if candidates.first.map(matches) == true { top += 1 }
                    if candidates.prefix(5).contains(where: matches) { recall += 1 }
                    // Report literal UI equality separately. Reuse the pre-existing
                    // complete-quotation check, never a substring or number match.
                    if answer.summary == pages[key] { literal += 1 }
                    let body = SearchQualityTests.answerBody(answer)
                    if answer.state == .grounded && body == pages[key] { correct += 1 }
                    if refs.count == 1 && invalid.isEmpty && answer.sourceCount == 1 { cited += 1 }
                    XCTAssertEqual(body, pages[key], q.query)
                } else if answer.state == .insufficientEvidence && answer.sourceCount == 0 && refs.isEmpty {
                    refused += 1
                }
                XCTAssertTrue(invalid.isEmpty, q.query)
            }
            for id in documents.values { try await library.removeDocument(id: id) }
            print("FROZEN \(suite.language) literal=\(literal)/4 top1=\(top)/4 recall5=\(recall)/4 answers=\(correct)/4 citations=\(cited)/4 wrong=\(wrong) refused=\(refused)/2")
            XCTAssertEqual(literal, suite.language == "ko" ? 3 : 4)
            XCTAssertEqual([top, recall, correct, cited, wrong, refused], [4, 4, 4, 4, 0, 2])
        }
    }
}

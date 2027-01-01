import CoreGraphics
import CoreText
import Foundation
import XCTest
@testable import AgentDocCore

final class PDFTablePageCandidateTests: XCTestCase {
    private struct Corpus: Decodable {
        struct Document: Decodable { let title: String; let pages: [String]; let expected: [String] }
        let language: String
        let seed: UInt64
        let rowHeader: String?
        let columns: [String]
        let row: String
        let question: String
        let documents: [Document]
    }

    @MainActor func testFrozenBilingualIndependentCandidatesUsingActualIndexedOriginals() async throws {
        let fixture = try XCTUnwrap(Bundle.module.url(forResource: "table-page-candidate-holdout", withExtension: "json",
                                                      subdirectory: "Fixtures"))
        let corpora = try JSONDecoder().decode([Corpus].self, from: Data(contentsOf: fixture))
        XCTAssertEqual(corpora.count, 2)
        for corpus in corpora {
            try await withLibrary { library, folder in
                var imported = [UserDocument]()
                var expected = Set<PDFTablePageCandidate>()
                var state = corpus.seed
                for spec in corpus.documents {
                    let pages = shuffle(spec.pages, state: &state)
                    let path = folder.appendingPathComponent(spec.title + ".pdf")
                    try write(pages, corpus: corpus, to: path)
                    let doc = try await library.importPDF(at: path)
                    imported.append(doc)
                    for (idx, kind) in pages.enumerated() where spec.expected.contains(kind) {
                        expected.insert(PDFTablePageCandidate(documentID: doc.id, pageNumber: idx + 1))
                    }
                }
                let baseline = try await library.ask(corpus.question)
                let old = Set(baseline.results.prefix(5).map { PDFTablePageCandidate(documentID: $0.chunk.documentID,
                                                                                   pageNumber: $0.chunk.pageNumber) })
                let clock = ContinuousClock()
                let started = clock.now
                let report = try await library.findOriginalPDFTablePages(documentIDs: imported.map(\.id),
                    rowHeader: corpus.rowHeader, columnHeaders: corpus.columns, rowLabel: corpus.row)
                let elapsed = started.duration(to: clock.now)
                XCTAssertEqual(Set(report.candidates), expected, "Unsupported hints must not become candidates (\(corpus.language))")
                XCTAssertLessThanOrEqual(report.originalPagesChecked, 16)
                XCTAssertLessThan(report.originalPagesChecked, corpus.documents.reduce(0) { $0 + $1.pages.count })
                print("TABLE-CANDIDATE|\(corpus.language)|baseline:\(old.intersection(expected).count)/\(expected.count)|candidate:\(report.candidates.count)/\(expected.count)|indexedHints:\(report.indexedHintPages)|nativeReads:\(report.originalPagesChecked)|elapsed:\(elapsed)")
                var duplicatedHeaders = corpus.columns
                duplicatedHeaders[1] = duplicatedHeaders[0]
                let ambiguous = try await library.findOriginalPDFTablePages(documentIDs: imported.map(\.id),
                    rowHeader: corpus.rowHeader, columnHeaders: duplicatedHeaders, rowLabel: corpus.row)
                XCTAssertTrue(ambiguous.candidates.isEmpty)
                XCTAssertEqual(ambiguous.originalPagesChecked, 0)
                let excluded = try await library.findOriginalPDFTablePages(documentIDs: [imported.last!.id],
                    rowHeader: corpus.rowHeader, columnHeaders: corpus.columns, rowLabel: corpus.row)
                XCTAssertTrue(excluded.candidates.isEmpty, "Do not silently look in another PDF")
                let later = try await library.ask(corpus.question)
                XCTAssertEqual(baseline.answer.summary, later.answer.summary)
                XCTAssertEqual(baseline.results.map(\.citation), later.results.map(\.citation))
                for document in await library.documents { try await library.removeDocument(id: document.id) }
            }
        }
    }

    @MainActor func testBudgetIsExplicitAndDoesNotPretendToHaveSeenEveryMatchingPage() async throws {
        let corpus = Corpus(language: "en", seed: 0, rowHeader: nil, columns: ["Delivered","Damage","Returned"],
                            row: "Blue Gloves", question: "", documents: [])
        try await withLibrary { library, folder in
            let url = folder.appendingPathComponent("Repeated register pages.pdf")
            try write(Array(repeating: "valid", count: 12), corpus: corpus, to: url)
            let pdf = try await library.importPDF(at: url)
            let other = try await library.importText(title: "Not a PDF", text: "Delivered Damage Returned Blue Gloves")
            let report = try await library.findOriginalPDFTablePages(documentIDs: [pdf.id, other.id], rowHeader: nil,
                columnHeaders: corpus.columns, rowLabel: corpus.row)
            XCTAssertEqual(report.indexedHintPages, 12)
            XCTAssertEqual(report.originalPagesChecked, 8)
            XCTAssertEqual(report.candidates.map(\.pageNumber), [1, 2, 3, 4, 5])
            XCTAssertTrue(report.wasLimited)
            for document in await library.documents { try await library.removeDocument(id: document.id) }
        }
    }

    @MainActor private func withLibrary(_ work: (AgentDocLibrary, URL) async throws -> Void) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try await work(AgentDocLibrary(indexURL: folder.appendingPathComponent("rank.sqlite")), folder)
    }

    private func shuffle(_ source: [String], state: inout UInt64) -> [String] {
        var list = source
        guard list.count > 1 else { return list }
        for i in stride(from: list.count - 1, through: 1, by: -1) {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            list.swapAt(i, Int((state >> 32) % UInt64(i + 1)))
        }
        return list
    }

    private func write(_ pages: [String], corpus: Corpus, to url: URL) throws {
        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        let pdf = try XCTUnwrap(CGContext(url as CFURL, mediaBox: &box, nil))
        let font = CTFontCreateWithName((corpus.language == "ko" ? "AppleSDGothicNeo-Regular" : "Helvetica") as CFString,
                                      13, nil)
        func draw(_ text: String, _ x: CGFloat, _ y: CGFloat, align: CGFloat = 0.5) {
            let attr = NSAttributedString(string: text, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font
            ])
            let line = CTLineCreateWithAttributedString(attr)
            pdf.textPosition = CGPoint(x: x - CTLineGetTypographicBounds(line, nil, nil, nil) * align, y: y)
            CTLineDraw(line, pdf)
        }
        let ko = corpus.language == "ko"
        for kind in pages {
            pdf.beginPDFPage(nil)
            defer { pdf.endPDFPage() }
            let rows = ko ? ["2021", corpus.row, "2023"] : ["Red Gloves", corpus.row, "Gold Gloves"]
            switch kind {
            case "noise":
                draw(ko ? "참가 행사 신청 절차 및 일별 근무 시간 공지" : "The storeroom application and shift schedule follows.", 285, 500)
            case "caption":
                let labels = ([corpus.rowHeader].compactMap { $0 } + corpus.columns).joined(separator: " ")
                draw(labels, 285, 652)
                draw(ko ? "참가 원칙을 설명합니다. \(corpus.row) 보고서에 표가 있습니다." :
                         "\(corpus.row) appear in the report. Delivered damage and returned policies follow.", 285, 593)
            default:
                if kind == "tiered" {
                    draw(ko ? "확정 합계" : "Preliminary", 246, 666)
                    draw(ko ? "잠정 집계" : "Final", 485, 666)
                }
                if let rowHeader = corpus.rowHeader { draw(rowHeader, 101, 640) }
                for (i, heading) in corpus.columns.enumerated() {
                    draw(kind == "wrongHeader" && i == 0 ? (ko ? "교육 신청 건수" : "Scheduled") : heading,
                         [246,381,493][i], 640)
                }
                for (i, original) in rows.enumerated() {
                    let y = CGFloat(607 - i * 28), candidate = i == 1
                    let label = candidate && kind == "missingRow" ? (ko ? "2027" : "Blue Sleeves")
                        : candidate && kind == "provisional" ? "\(original)p" : original
                    draw(label, 102, y)
                    draw(candidate && kind == "rounded" ? (ko ? "약 420" : "about 420") : "420", 246, y)
                    draw("18.4", 381, y)
                    draw("8", 493, y)
                }
            }
        }
        pdf.closePDF()
    }
}

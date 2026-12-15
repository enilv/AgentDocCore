import CoreGraphics
import CoreText
import CryptoKit
import Darwin
import Foundation
import XCTest
@testable import AgentDocCore

/// Converted from Tests/Probes/SearchQualityProbe.swift.
///
/// The probe drove SwiftData (`ModelContainer`/`ModelContext`/
/// `FetchDescriptor`) and the product's `ImportLibraryWriter` against
/// an externally supplied suite JSON, an optional user PDF (matched by
/// SHA-256), and a report file. The package speaks DTOs, so the
/// storage side now drives the reference `InMemoryDocumentLibrary`
/// publisher and reads documents/chunks/candidates back as DTOs
/// (candidates sorted by frequency descending, matching the app's
/// `@Query` ordering the probe reproduced). The incomplete-FTS
/// fallback label is "In-memory" instead of "SwiftData".
///
/// Preserved: suite schema and validation, the scorer self-checks
/// (numeric boundaries, snippet vacuity, relationship mutations,
/// subject dropping, reference bypass, citation binding/mutations,
/// duplicate and uncited citations, polarity, fabricated refusal and
/// diagnostic), the empty-library check, backend controls for the
/// indexed and forced-fallback paths, gold selection, per-case
/// rewrite/top1/recall/answer/citation/polarity/scope/oracle scoring,
/// pass/failure-stage rules, and the metric/report aggregation
/// (encoded and decoded in memory instead of written to a file).
///
/// Not carried over: the command-line options (`--suite`, `--pdf`,
/// `--report`, `--source-hash`, `--temporary-root`, `--timing-mode`)
/// and the external suite/real-PDF inputs. A user-supplied suite or
/// PDF is a personal fixture and does not belong in this package's
/// test target. The smoke test and bundled synthetic suites share the
/// same generated-PDF evaluation and run both search paths.
final class SearchQualityTests: XCTestCase {
    private struct QualityFailure: Error { let code: String }
    private nonisolated static func check(_ valid: Bool, _ code: String) throws {
        if !valid { throw QualityFailure(code: code) }
    }

    private struct Corpus: Decodable {
        let version: Int
        let documents: [FixtureDocument]
        let cases: [QuestionFamily]
    }
    private struct FixtureDocument: Decodable {
        let id: String
        let title: String
        let pages: [String]?
        let pdfSHA256: String?
    }
    private struct QuestionFamily: Decodable {
        let id: String
        let variants: [Variant]
        let document: String?
        let pages: [Int]
        let evidenceAll: [String]
        let answerAll: [String]
        let rewriteAny: [String]
        let highlightCategory: String?
        let highlightAll: [String]?
        let scope: String?
        let refusal: Bool
    }
    private struct Variant: Decodable {
        let kind: String
        let query: String
    }
    private struct CaseResult: Codable {
        let id: String
        let kind: String
        let backend: String
        let refusalCase: Bool
        let rewrite: Bool
        let top1: Bool
        let firstGoldRank: Int?
        let recall5: Bool
        let answer: Bool
        let citation: Bool
        let polarity: Bool
        let ftsResultCount: Int
        let fallbackResultCount: Int
        let oracleAnswer: Bool
        let scope: Bool
        let passed: Bool
        let firstFailure: String?
        let elapsedMS: Double
        let stageMS: [String: Double]
    }
    private struct Metric: Codable {
        let total: Int
        let passed: Int
        let rewrite: Int
        let top1: Int
        let mrr5: Double
        let recall5: Int
        let answer: Int
        let citation: Int
        let polarity: Int
        let ftsResultCount: Int
        let fallbackResultCount: Int
        let oracleAnswer: Int
        let refusalTotal: Int
        let refusalPassed: Int
        let p50MS: Double
        let p95MS: Double
    }
    private struct QualityReport: Codable {
        let version: Int
        let status: String
        let runID: UUID
        let timingMode: String
        let suiteSHA256: String
        let pdfSHA256: [String]
        let provider: String
        let documentCount: Int
        let pageCount: Int
        let chunkCount: Int
        let familyCount: Int
        let questionCount: Int
        let rebuildMS: Double
        let importMS: Double
        let queryMS: Double
        let totals: Metric
        let byKind: [String: Metric]
        let byBackend: [String: Metric]
        let failuresByStage: [String: Int]
        let cases: [CaseResult]
    }

    // Synthetic suite replacing the probe's external --suite file.
    // Direct, scoped, and refusal families over two generated PDFs.
    private static let syntheticSuite = #"""
    {"version":1,
     "documents":[
       {"id":"alpha-manual","title":"Alpha Manual",
        "pages":["타이어 공기압은 42 psi입니다.","배터리 보증 기간은 16개월입니다."]},
       {"id":"beta-guide","title":"Beta Guide",
        "pages":["필터 교체 주기는 6개월입니다."]}],
     "cases":[
       {"id":"tire-pressure",
        "variants":[{"kind":"direct","query":"타이어 공기압은 얼마인가요?"}],
        "document":"alpha-manual","pages":[1],
        "evidenceAll":["42 psi"],"answerAll":["42 psi"],
        "rewriteAny":["공기압"],"refusal":false},
       {"id":"filter-interval",
        "variants":[{"kind":"scope","query":"필터 교체 주기는 얼마인가요?"}],
        "document":"beta-guide","pages":[1],
        "evidenceAll":["6개월"],"answerAll":["6개월"],
        "rewriteAny":["필터"],"scope":"beta-guide","refusal":false},
       {"id":"no-answer",
        "variants":[{"kind":"no-answer","query":"우주선 연료 주입량은 얼마인가요?"}],
        "pages":[],"evidenceAll":[],"answerAll":[],
        "rewriteAny":[],"refusal":true}]}
    """#

    @MainActor
    func testShortMeasurementSurvivesPublicPDFImport() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let pdf = root.appendingPathComponent("Gauge.pdf")
        let statement = "타이어 공기압은 36 psi입니다."
        try Self.makePDF(["1", statement], at: pdf)
        let library = AgentDocLibrary(indexURL: root.appendingPathComponent("index.sqlite"))
        let document = try await library.importPDF(at: pdf)
        do {
            let result = try await library.ask("타이어 공기압은 얼마인가요?")
            XCTAssertEqual(result.answer.state, .grounded)
            XCTAssertTrue(result.answer.summary.contains(statement))
            let row = try XCTUnwrap(result.results.first)
            XCTAssertEqual(row.chunk.documentID, document.id)
            XCTAssertEqual(row.chunk.pageNumber, 2)
            XCTAssertEqual(result.answer.snippets.first?.sourceChunkID, row.chunk.id)
            XCTAssertEqual(result.answer.snippets.first?.citation, row.chunk.citation)
            XCTAssertEqual(result.answer.snippets.first?.body, statement)
        } catch {
            try await library.removeDocument(id: document.id)
            throw error
        }
        try await library.removeDocument(id: document.id)
    }

    // MainActor: DocumentQuestionService.ask and
    // SQLiteDocumentSearchIndex.search share the MainActor-isolated
    // cached corpus statistics.
    @MainActor
    func testSearchQualitySuite() async throws {
        try Self.scorerChecks()
        let suiteData = Data(Self.syntheticSuite.utf8)
        // The validator must reject a refusal family carrying gold and
        // a duplicate document id, not just accept the valid suite.
        let invalid = #"{"version":1,"documents":[{"id":"sample","title":"Sample","pages":["Text"]},{"id":"sample","title":"Other","pages":["Text"]}],"cases":[{"id":"case","variants":[{"kind":"no-answer","query":"q"}],"document":"sample","pages":[1],"evidenceAll":["Text"],"answerAll":[],"rewriteAny":[],"refusal":true}]}"#
        XCTAssertThrowsError(try Self.validate(JSONDecoder().decode(Corpus.self, from: Data(invalid.utf8))))

        let decoded = try await evaluate(suiteData)
        XCTAssertEqual(decoded.status, "PASS", "failures by stage: \(decoded.failuresByStage)")
        XCTAssertEqual(decoded.totals.total, decoded.cases.count)
        XCTAssertEqual(decoded.totals.passed, decoded.cases.count)
        XCTAssertEqual(decoded.totals.refusalPassed, decoded.totals.refusalTotal)
        XCTAssertEqual(Set(decoded.byBackend.keys), ["indexed", "forced-fallback"])
        XCTAssertEqual(decoded.questionCount, 3)
        XCTAssertEqual(decoded.cases.count, 6)
    }

    @MainActor
    func testSyntheticBaseline() async throws {
        let suites = [
            ("search-quality", 113), ("specification-new-documents", 16), ("conditions", 7),
            ("community", 15), ("travel", 6)
        ]
        for (name, count) in suites {
            let url = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures"))
            let report = try await evaluate(Data(contentsOf: url))
            XCTAssertEqual(report.questionCount, count)
            XCTAssertEqual(report.chunkCount, report.pageCount)
            XCTAssertEqual(report.cases.count, count * 2)
            let indexed = try XCTUnwrap(report.byBackend["indexed"])
            XCTAssertGreaterThan(indexed.ftsResultCount, 0)
            XCTAssertEqual(report.byBackend["forced-fallback"]?.ftsResultCount, 0)
            print("QUALITY \(name) pages=\(report.pageCount) chunks=\(report.chunkCount) importMS=\(report.importMS) rebuildMS=\(report.rebuildMS)")
            for path in ["indexed", "forced-fallback"] {
                let rows = report.cases.filter { $0.backend == path }
                let metric = try XCTUnwrap(report.byBackend[path])
                XCTAssertEqual(rows.count, count)
                let searchMS = rows.map { row in
                    row.elapsedMS - (row.stageMS["rewrite"] ?? 0) - (row.stageMS["answer"] ?? 0)
                }.sorted()
                print("RETRIEVAL \(path) p50MS=\(searchMS[(count - 1) / 2]) p95MS=\(searchMS[Int(ceil(Double(count) * 0.95)) - 1])")
                let misses = rows.filter { !$0.passed }
                XCTAssertEqual(Set(rows.map(\.id)).count, count)
                XCTAssertTrue(rows.allSatisfy(\.scope))
                XCTAssertEqual(metric.top1, count - metric.refusalTotal)
                XCTAssertEqual(metric.recall5, count - metric.refusalTotal)
                XCTAssertEqual(metric.mrr5, 1)
                XCTAssertEqual(metric.passed, count, "\(name) \(path) misses: \(misses.map(\.id))")
                XCTAssertEqual(metric.refusalPassed, metric.refusalTotal)
                print("QUALITY \(name) \(path) \(metric)")
                print("QUALITY misses", misses.map { $0.id + "/" + ($0.firstFailure ?? "unknown") })
                for kind in Set(rows.map(\.kind)).sorted() {
                    let group = rows.filter { $0.kind == kind }
                    print("GROUP \(kind) \(group.filter(\.passed).count)/\(group.count)")
                }
            }
        }
        var usage = rusage()
        if getrusage(RUSAGE_SELF, &usage) == 0 {
            print("QUALITY processPeakRSSBytes=\(usage.ru_maxrss)")
        }
    }

    @MainActor
    private func evaluate(_ suiteData: Data) async throws -> QualityReport {
        let check = Self.check
        let corpus = try JSONDecoder().decode(Corpus.self, from: suiteData)
        try Self.validate(corpus)
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentdoc-quality-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let index = SQLiteDocumentSearchIndex(databaseURL: root.appendingPathComponent("index.sqlite"))
        let fallback = SQLiteDocumentSearchIndex(databaseURL: root.appendingPathComponent("empty.sqlite"))
        let empty = DocumentQuestionService.ask("임의 질문", chunks: [], expressionCandidates: [], index: fallback)
        try check(empty.answer.state == .noDocuments && empty.answer.sourceCount == 0 && empty.results.isEmpty, "empty-library")
        let library = InMemoryDocumentLibrary(searchIndex: index)
        let store = ImportJobStore(root: root.appendingPathComponent("jobs"))
        let engine = DocumentImportEngine(store: store, originals: root.appendingPathComponent("originals"))
        var documentIDs: [String: UUID] = [:]
        var pageCount = 0
        let clock = ContinuousClock()
        var importMS = 0.0
        for (position, document) in corpus.documents.enumerated() {
            let sourceDirectory = root.appendingPathComponent("inputs").appendingPathComponent(document.id)
            try FileManager.default.createDirectory(at: sourceDirectory, withIntermediateDirectories: true)
            let source = sourceDirectory.appendingPathComponent(document.title).appendingPathExtension("pdf")
            // The synthetic suite carries pages only; the probe's
            // fingerprint-matched external PDF path is not carried over.
            try check(document.pdfSHA256 == nil, "external-pdf-not-supported")
            try Self.makePDF(document.pages!, at: source)
            try check(FileManager.default.fileExists(atPath: source.path), "source-not-created")
            let importStart = clock.now
            let job: DocumentImportJob
            do { job = try await engine.start(source: source, publisher: library, progress: { _ in }) }
            catch let error as ImportFailure { throw QualityFailure(code: "import-\(position)-" + error.rawValue) }
            importMS += Self.milliseconds(importStart.duration(to: clock.now))
            try check(job.processedPages == job.pageCount && job.chunkCount > 0, "import-incomplete")
            try check(job.title == document.title, "source-title")
            documentIDs[document.id] = job.documentID
            pageCount += job.pageCount
        }
        let documents = await library.documents
        let chunks = await library.allChunks
        // Match the deterministic ordering used by the app's @Query.
        let candidates = await library.allCandidates.sorted { $0.frequency > $1.frequency }
        try check(documents.count == corpus.documents.count && index.status().indexedChunkCount == chunks.count, "storage-membership")
        for fixture in corpus.documents {
            try check(chunks.filter { $0.documentID == documentIDs[fixture.id] }.allSatisfy { $0.documentTitle == fixture.title }, "chunk-title")
        }
        let rebuildStart = clock.now
        let rebuilt = SQLiteDocumentSearchIndex(databaseURL: root.appendingPathComponent("rebuilt.sqlite"))
        try rebuilt.rebuild(with: chunks)
        let rebuildMS = Self.milliseconds(rebuildStart.duration(to: clock.now))
        try check(rebuilt.status().indexedChunkCount == chunks.count, "rebuild-count")
        let backends = [("indexed", index), ("forced-fallback", fallback)]
        try Self.backendChecks(backends, populated: index)

        var records: [CaseResult] = []
        let queryStart = clock.now
        for family in corpus.cases {
            let selected = family.scope.map { key in chunks.filter { $0.documentID == documentIDs[key] } } ?? chunks
            let gold = selected.filter { $0.documentID == documentIDs[family.document ?? ""] && family.pages.contains($0.pageNumber) && Self.containsAll($0.body, family.evidenceAll) }
                .sorted { $0.ordinal < $1.ordinal }
            try check(family.refusal || !gold.isEmpty, "gold-not-in-imported-page-" + family.id)
            for (variantIndex, variant) in family.variants.enumerated() {
                for (backend, searchIndex) in backends {
                    let start = clock.now
                    let trace = SearchPhaseTrace()
                    let execution = DocumentQuestionService.ask(variant.query, chunks: selected,
                        expressionCandidates: candidates, index: searchIndex, trace: trace)
                    let elapsed = Self.milliseconds(start.duration(to: clock.now))
                    let matchesGold: (DocumentSearchResult) -> Bool = { result in
                        gold.contains { $0.id == result.chunk.id }
                    }
                    let top1 = execution.results.first.map(matchesGold) ?? false
                    let rank = execution.results.prefix(5).firstIndex(where: matchesGold).map { $0 + 1 }
                    let recall = rank != nil
                    let canonical = execution.rewrite.primaryTerms + execution.rewrite.expandedTerms
                    let rewrite = family.rewriteAny.isEmpty || family.rewriteAny.contains { expected in
                        canonical.contains { Self.fold($0) == Self.fold(expected) }
                    }
                    let answered = Self.answerMatches(execution.answer, family: family, gold: gold, rewrite: execution.rewrite)
                    let cited = Self.citationMatches(execution.answer, results: execution.results, gold: gold, refusal: family.refusal, rewrite: execution.rewrite)
                        && (family.refusal || execution.answer.snippets.contains { snippet in
                            gold.contains { $0.id == snippet.sourceChunkID && $0.citation == snippet.citation && $0.body == snippet.body }
                                && Self.containsAll(snippet.body, family.evidenceAll)
                        })
                    let polarity = Self.polarityMatches(execution.answer)
                    let scoped = execution.results.allSatisfy { result in selected.contains { $0.id == result.chunk.id } }
                    let oracleResults = gold.prefix(1).map { DocumentSearchResult(chunk: $0, score: 100, matchedTerms: []) }
                    let oracle = GroundedAnswerService.answer(query: variant.query, rewrite: execution.rewrite,
                        results: oracleResults, documentCount: documents.count)
                    let oraclePass = Self.answerMatches(oracle, family: family, gold: gold, rewrite: execution.rewrite) && Self.polarityMatches(oracle)
                        && Self.citationMatches(oracle, results: oracleResults, gold: gold, refusal: family.refusal, rewrite: execution.rewrite)
                        && (family.refusal || oracle.snippets.contains { Self.containsAll($0.body, family.evidenceAll) })
                    // Canonical terms are diagnostic, not a reason to fail an
                    // otherwise correct user-visible answer.
                    let passed = family.refusal ? answered && cited && scoped : top1 && answered && cited && scoped && polarity
                    let failure: String? = passed ? nil : !scoped ? "scope" : family.refusal ? "refusal"
                        : !recall ? "retrieval-miss" : !top1 ? "ranking"
                        : !answered ? "answer" : !polarity ? "polarity" : "citation"
                    records.append(CaseResult(id: "\(family.id)-\(variantIndex + 1)", kind: variant.kind,
                        backend: backend, refusalCase: family.refusal, rewrite: rewrite, top1: top1,
                        firstGoldRank: rank, recall5: recall, answer: answered, citation: cited, polarity: polarity,
                        ftsResultCount: execution.results.filter { $0.sourceLabel == "SQLite FTS" }.count,
                        fallbackResultCount: execution.results.filter { $0.sourceLabel == "In-memory" }.count,
                        oracleAnswer: oraclePass,
                        scope: scoped, passed: passed, firstFailure: failure, elapsedMS: elapsed, stageMS: trace.milliseconds))
                }
            }
        }
        let report = QualityReport(version: 2, status: records.allSatisfy(\.passed) ? "PASS" : "FAIL",
            runID: UUID(), timingMode: "phase-trace", suiteSHA256: Self.digest(suiteData),
            pdfSHA256: corpus.documents.compactMap(\.pdfSHA256), provider: "production-local-rules",
            documentCount: documents.count, pageCount: pageCount, chunkCount: chunks.count,
            familyCount: corpus.cases.count, questionCount: corpus.cases.reduce(0) { $0 + $1.variants.count },
            rebuildMS: rebuildMS, importMS: importMS, queryMS: Self.milliseconds(queryStart.duration(to: clock.now)), totals: Self.metric(records),
            byKind: Dictionary(grouping: records, by: \.kind).mapValues(Self.metric),
            byBackend: Dictionary(grouping: records, by: \.backend).mapValues(Self.metric),
            failuresByStage: Dictionary(grouping: records.compactMap(\.firstFailure), by: { $0 }).mapValues(\.count), cases: records)
        // The probe wrote this report to --report; here it round-trips
        // in memory so the aggregation stays covered without a file.
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try JSONDecoder().decode(QualityReport.self, from: encoder.encode(report))
    }

    private nonisolated static func answerMatches(_ answer: GroundedAnswer, family: QuestionFamily, gold: [DocumentChunk], rewrite: QueryRewritePreview? = nil) -> Bool {
        if family.refusal { return refusalMatches(answer, rewrite: rewrite) }
        guard factsSupported(answer, by: gold, rewrite: rewrite) else { return false }
        // Snippets are not the answer. A right paragraph beneath a wrong summary must fail.
        let summary = answerBody(answer)
        let visible = summary + "\n" + answer.highlights.filter { $0.category != .reference }.map(\.text).joined(separator: "\n")
        guard containsAll(visible, family.answerAll) else { return false }
        if let category = family.highlightCategory {
            return answer.highlights.contains { $0.category.rawValue == category && containsAll($0.text, family.highlightAll ?? []) }
        }
        return true
    }

    private nonisolated static func factsSupported(_ answer: GroundedAnswer, by gold: [DocumentChunk], rewrite: QueryRewritePreview?) -> Bool {
        guard answer.state == .grounded else { return false }
        // This product currently composes extractive answers. Every asserted
        // sentence must be supported by the gold text, not rescued by a correct
        // metric in another field or by a correct citation underneath it.
        let summary = answerBody(answer)
        guard completeStatement(summary, in: gold) else { return false }
        for highlight in answer.highlights {
            switch highlight.category {
            case .metric:
                guard gold.contains(where: { containsAll($0.body, [highlight.text]) }) else { return false }
            case .reference:
                // A single exact quotation must equal the entire cited source.
                if answer.title == "관련 원문을 확인했습니다" {
                    guard answer.sourceCount == 1, answer.snippets.count == 1,
                          answer.highlights.count == 1, highlight.label == "원문·조건",
                          highlight.text == summary, answer.snippets.first?.body == summary,
                          gold.contains(where: { $0.body.utf8.elementsEqual(summary.utf8) }) else { return false }
                    continue
                }
                guard let rewrite else { return false }
                let allowed = rewrite.requiredTerms.isEmpty
                    ? "검색 결과 문단을 참고해 답변을 구성했습니다."
                    : "\(rewrite.requiredTerms.prefix(4).joined(separator: ", ")) 문맥을 기준으로 근거를 확인했습니다."
                guard highlight.text == allowed else { return false }
            default:
                guard completeStatement(highlight.text, in: gold) else { return false }
            }
        }
        return true
    }

    private nonisolated static func answerBody(_ answer: GroundedAnswer) -> String {
        if answer.title == "관련 원문을 확인했습니다", answer.sourceCount == 1,
           let quote = answer.snippets.first?.body, answer.summary == "관련 원문입니다.\n\n" + quote {
            return quote
        }
        return answer.summary
    }

    private nonisolated static func completeStatement(_ text: String, in gold: [DocumentChunk]) -> Bool {
        guard !text.hasSuffix("...") else { return false }
        func key(_ value: String) -> String {
            fold(value).trimmingCharacters(in: CharacterSet(charactersIn: ".!?"))
        }
        let expected = key(text)
        guard !expected.isEmpty else { return false }
        return gold.contains { chunk in
            let statements = chunk.body.replacingOccurrences(of: #"(?<=[.!?])\s+"#, with: "\u{001F}", options: .regularExpression).components(separatedBy: "\u{001F}") + chunk.body.components(separatedBy: .newlines)
            return ([chunk.body] + statements).contains { key($0) == expected }
        }
    }

    private nonisolated static func refusalMatches(_ answer: GroundedAnswer, rewrite: QueryRewritePreview? = nil) -> Bool {
        guard let rewrite, answer.state == .insufficientEvidence && answer.sourceCount == 0,
              answer.title == "문서 근거를 찾지 못했습니다",
              answer.summary.range(of: #"^[1-9][0-9]*개 문서에서 질문에 답할 근거를 찾지 못했습니다\. 문서 이름이나 핵심 단어를 넣어 다시 질문해 보세요\.$"#, options: .regularExpression) != nil,
              answer.highlights.count == 3, answer.snippets.count == 1 else { return false }
        let highlights = answer.highlights
        return highlights[0].category == .reference
            && highlights[0].text == (rewrite.normalizedQuery.isEmpty ? rewrite.originalQuery : rewrite.normalizedQuery)
            && highlights[1].category == .actionRequired && highlights[1].text == "문서 이름, 제품명, 핵심 명사를 함께 입력"
            && highlights[2].category == .condition && highlights[2].text == "이 검색어는 이후 사용자 표현 사전 후보로 기록할 수 있습니다."
            && answer.snippets[0].title == "검색 기준" && answer.snippets[0].citation == "AgentDoc 질문 의도 분석"
            && answer.snippets[0].body == rewrite.explanation
            && answer.snippets[0].sourceChunkID == nil
    }

    private nonisolated static func citationMatches(_ answer: GroundedAnswer, results: [DocumentSearchResult], gold: [DocumentChunk], refusal: Bool, rewrite: QueryRewritePreview? = nil) -> Bool {
        if refusal { return refusalMatches(answer, rewrite: rewrite) }
        let ids = answer.snippets.compactMap(\.sourceChunkID)
        guard answer.state == .grounded, !ids.isEmpty,
              ids.count == answer.snippets.count, Set(ids).count == ids.count,
              answer.sourceCount == ids.count else { return false }
        let allBound = answer.snippets.allSatisfy { snippet in
            results.contains { result in
                result.chunk.id == snippet.sourceChunkID && snippet.citation == result.chunk.citation
                    && snippet.body == result.chunk.body && snippet.title == result.chunk.title
            }
        }
        let citedChunks = results.filter { ids.contains($0.chunk.id) }.map(\.chunk)
        return allBound && factsSupported(answer, by: citedChunks, rewrite: rewrite)
            && answer.snippets.contains { snippet in gold.contains { $0.id == snippet.sourceChunkID && $0.citation == snippet.citation && $0.body == snippet.body } }
    }

    private nonisolated static func polarityMatches(_ answer: GroundedAnswer) -> Bool {
        !answer.highlights.contains { highlight in
            highlight.category == .actionRequired && ["하지 마", "금지", "마십시오", "마세요"].contains { highlight.text.contains($0) }
        }
    }

    private nonisolated static func fold(_ text: String) -> String { text.lowercased().filter { !$0.isWhitespace } }
    private nonisolated static func containsAll(_ text: String, _ terms: [String]) -> Bool {
        let value = text.lowercased()
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"([+\-−])\s+(?=[0-9])"#, with: "$1", options: .regularExpression)
        return terms.allSatisfy { term in
            let expected = fold(term)
            let startsNumeric = expected.first?.isNumber == true
            let identifier = expected.range(of: #"^[a-z]+[0-9]+$"#, options: .regularExpression) != nil
            let prefix = startsNumeric ? #"(?<![0-9.,+\-−])"# : identifier ? #"(?<![a-z0-9])"# : ""
            let suffix: String
            if identifier { suffix = #"(?![a-z0-9])"# }
            else if expected.last?.isNumber == true { suffix = #"(?![0-9.,])"# }
            else if startsNumeric && expected.last?.isASCII == true && expected.last?.isLetter == true { suffix = #"(?![a-z0-9])"# }
            else { suffix = "" }
            var pattern = ""
            var previous: Character?
            for character in term.lowercased() {
                if character.isWhitespace {
                    if previous?.isWhitespace != true { pattern += #"\s*"# }
                } else {
                    if previous?.isNumber == true && character.isLetter { pattern += #"\s*"# }
                    pattern += NSRegularExpression.escapedPattern(for: String(character))
                }
                previous = character
            }
            return value.range(of: prefix + pattern + suffix, options: .regularExpression) != nil
        }
    }
    private nonisolated static func milliseconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
    }
    private nonisolated static func metric(_ cases: [CaseResult]) -> Metric {
        let times = cases.map(\.elapsedMS).sorted()
        func percentile(_ p: Double) -> Double { times.isEmpty ? 0 : times[min(times.count - 1, Int(ceil(Double(times.count) * p)) - 1)] }
        let answerable = cases.filter { !$0.refusalCase }
        let reciprocalSum = answerable.compactMap(\.firstGoldRank).reduce(0.0) { $0 + 1 / Double($1) }
        return Metric(total: cases.count, passed: cases.filter(\.passed).count,
            rewrite: answerable.filter(\.rewrite).count,
            top1: answerable.filter(\.top1).count,
            mrr5: reciprocalSum / Double(max(1, answerable.count)), recall5: answerable.filter(\.recall5).count,
            answer: answerable.filter(\.answer).count, citation: answerable.filter(\.citation).count,
            polarity: answerable.filter(\.polarity).count,
            ftsResultCount: cases.reduce(0) { $0 + $1.ftsResultCount },
            fallbackResultCount: cases.reduce(0) { $0 + $1.fallbackResultCount },
            oracleAnswer: answerable.filter(\.oracleAnswer).count,
            refusalTotal: cases.filter(\.refusalCase).count,
            refusalPassed: cases.filter { $0.refusalCase && $0.passed }.count,
            p50MS: percentile(0.50), p95MS: percentile(0.95))
    }
    private nonisolated static func validate(_ corpus: Corpus) throws {
        try check(corpus.version == 1 && !corpus.documents.isEmpty && !corpus.cases.isEmpty, "empty-suite")
        func safeID(_ id: String) -> Bool { id.range(of: #"^[a-z0-9][a-z0-9-]{0,63}$"#, options: .regularExpression) != nil }
        let ids = Set(corpus.documents.map(\.id))
        try check(ids.count == corpus.documents.count && ids.allSatisfy(safeID), "document-ids")
        try check(Set(corpus.cases.map(\.id)).count == corpus.cases.count, "case-ids")
        for doc in corpus.documents {
            try check(!doc.title.isEmpty && doc.title != "." && doc.title != ".." && !doc.title.contains("/") && !doc.title.contains("\\") && !doc.title.contains("\0"), "source-title")
            try check((doc.pages != nil) != (doc.pdfSHA256 != nil), "source-kind")
            if let pages = doc.pages { try check(!pages.isEmpty && pages.allSatisfy { !$0.isEmpty }, "empty-pages") }
        }
        for family in corpus.cases {
            let kinds: Set<String> = ["direct", "colloquial", "inflection", "english", "spacing", "long", "numeric", "typo", "polarity", "no-answer", "scope"]
            try check(safeID(family.id) && !family.variants.isEmpty && family.variants.allSatisfy { kinds.contains($0.kind) && !$0.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }, "variants")
            try check(family.scope == nil || ids.contains(family.scope!), "scope-id")
            if family.refusal {
                try check(family.document == nil && family.pages.isEmpty && family.evidenceAll.isEmpty && family.answerAll.isEmpty, "refusal-gold")
            } else {
                try check(ids.contains(family.document ?? "") && !family.pages.isEmpty && family.pages.allSatisfy { $0 > 0 } && !family.evidenceAll.isEmpty && !family.answerAll.isEmpty, "missing-gold")
            }
            try check((family.evidenceAll + family.answerAll + family.rewriteAny + (family.highlightAll ?? [])).allSatisfy { !fold($0).isEmpty }, "vacuous-expectation")
        }
    }
    private nonisolated static func scorerChecks() throws {
        try check(containsAll("압력 36 psi", ["36psi"]) && !containsAll("136 psi", ["36 psi"]), "metric-scorer")
        try check(!containsAll("750 Wh", ["750 W"]) && !containsAll("-2.5 kg", ["2.5 kg"])
            && !containsAll("−2.5 kg", ["2.5 kg"]) && !containsAll("1,036 psi", ["36 psi"])
            && !containsAll("50", ["5"]) && !containsAll("B2000", ["B200"])
            && containsAll("750W", ["750 W"]) && containsAll("2.5 kg입니다", ["2.5 kg"])
            && containsAll("19 270(39)", ["270(39)"]) && containsAll("255/60 R19 1,702 mm", ["255/60 R19"])
            && !containsAll("- 2.5 kg", ["2.5 kg"]), "numeric-boundaries")
        let valid = #"{"version":1,"documents":[{"id":"sample","title":"Sample","pages":["Text"]}],"cases":[{"id":"case","variants":[{"kind":"direct","query":"q"}],"document":"sample","pages":[1],"evidenceAll":["Text"],"answerAll":["42 psi"],"rewriteAny":[],"refusal":false}]}"#
        let family = try JSONDecoder().decode(Corpus.self, from: Data(valid.utf8)).cases[0]
        let snippet = EvidenceSnippet(title: "Source", body: "42 psi", citation: "Sample · p.1")
        let wrong = GroundedAnswer(state: .grounded, title: "Answer", summary: "136 psi", highlights: [], snippets: [snippet], confidenceLabel: "", sourceCount: 1, footerNote: "")
        let gold = DocumentChunk(documentID: UUID(), documentTitle: "Sample", pageNumber: 1, ordinal: 0, title: "Source", body: "압력은 42 psi입니다.", normalizedText: "")
        let validAnswer = GroundedAnswer(state: .grounded, title: "Answer", summary: "압력은 42 psi입니다.", highlights: [EvidenceHighlight(category: .metric, label: "Metric", text: "42 psi")], snippets: [snippet], confidenceLabel: "", sourceCount: 1, footerNote: "")
        try check(answerMatches(validAnswer, family: family, gold: [gold]), "valid-answer-control")
        try check(!answerMatches(wrong, family: family, gold: [gold]), "snippet-vacuity")
        let contradiction = GroundedAnswer(state: .grounded, title: "Answer", summary: "압력은 136 psi입니다.", highlights: validAnswer.highlights, snippets: [snippet], confidenceLabel: "", sourceCount: 1, footerNote: "")
        try check(!answerMatches(contradiction, family: family, gold: [gold]), "contradictory-summary")
        let relationGold = DocumentChunk(documentID: UUID(), documentTitle: "Sample", pageNumber: 1, ordinal: 0, title: "Source", body: "앞 공기압은 42 psi이고 뒤 공기압은 44 psi입니다. 0.5 A 이상에서는 연결하지 마십시오. 집진 필터를 물로 세척하지 마십시오.", normalizedText: "")
        for mutation in ["앞 공기압은 44 psi이고 뒤 공기압은 42 psi입니다.", "0.5 A 이하에서는 연결하지 마십시오.", "집진 필터를 물로 세척하십시오."] {
            let mutated = GroundedAnswer(state: .grounded, title: "Answer", summary: mutation, highlights: validAnswer.highlights, snippets: [snippet], confidenceLabel: "", sourceCount: 1, footerNote: "")
            try check(!answerMatches(mutated, family: family, gold: [relationGold]), "relationship-mutation")
        }
        let wrongAction = GroundedAnswer(state: .grounded, title: "Answer", summary: relationGold.body, highlights: validAnswer.highlights + [EvidenceHighlight(category: .actionRequired, label: "Action", text: "집진 필터를 물로 세척하십시오.")], snippets: [snippet], confidenceLabel: "", sourceCount: 1, footerNote: "")
        try check(!answerMatches(wrongAction, family: family, gold: [relationGold]), "contradictory-action")
        let subjectGold = DocumentChunk(documentID: UUID(), documentTitle: "Sample", pageNumber: 1, ordinal: 0, title: "Source", body: "집진 필터를 물로 세척하지 마십시오. 프리필터만 물로 세척할 수 있습니다. 압력은 42 psi입니다.", normalizedText: "")
        let droppedSubject = GroundedAnswer(state: .grounded, title: "Answer", summary: "물로 세척할 수 있습니다.", highlights: validAnswer.highlights, snippets: [snippet], confidenceLabel: "", sourceCount: 1, footerNote: "")
        try check(!answerMatches(droppedSubject, family: family, gold: [subjectGold]), "subject-dropping")
        let referenceBypass = GroundedAnswer(state: .grounded, title: "Answer", summary: gold.body, highlights: [EvidenceHighlight(category: .reference, label: "Reference", text: "압력은 42 psi가 아니라 99 psi입니다.")], snippets: [snippet], confidenceLabel: "", sourceCount: 1, footerNote: "")
        let referencePreview = QueryRewritePreview(originalQuery: "", normalizedQuery: "", intentLabel: "", primaryTerms: [], explanation: "")
        let validReference = GroundedAnswer(state: .grounded, title: "Answer", summary: gold.body, highlights: [EvidenceHighlight(category: .reference, label: "Reference", text: "검색 결과 문단을 참고해 답변을 구성했습니다.")], snippets: [snippet], confidenceLabel: "", sourceCount: 1, footerNote: "")
        try check(answerMatches(validReference, family: family, gold: [gold], rewrite: referencePreview)
            && !answerMatches(referenceBypass, family: family, gold: [gold], rewrite: referencePreview), "reference-bypass")
        try check(!citationMatches(wrong, results: [], gold: [], refusal: false), "citation-vacuity")
        let bound = EvidenceSnippet(title: gold.title, body: gold.body, citation: gold.citation, sourceChunkID: gold.id)
        let result = DocumentSearchResult(chunk: gold, score: 1, matchedTerms: [])
        func cited(_ snippets: [EvidenceSnippet]) -> GroundedAnswer {
            GroundedAnswer(state: .grounded, title: "Answer", summary: gold.body, highlights: [], snippets: snippets, confidenceLabel: "", sourceCount: snippets.count, footerNote: "")
        }
        try check(citationMatches(cited([bound]), results: [result], gold: [gold], refusal: false), "bound-citation-control")
        for mutation in [
            EvidenceSnippet(title: gold.title, body: gold.body, citation: gold.citation),
            EvidenceSnippet(title: gold.title, body: gold.body, citation: gold.citation, sourceChunkID: UUID()),
            EvidenceSnippet(title: gold.title, body: "42 psi", citation: gold.citation, sourceChunkID: gold.id),
            EvidenceSnippet(title: gold.title, body: gold.body, citation: "Sample · p.2", sourceChunkID: gold.id)
        ] {
            try check(!citationMatches(cited([mutation]), results: [result], gold: [gold], refusal: false), "citation-mutation")
        }
        try check(!citationMatches(cited([bound, bound]), results: [result], gold: [gold], refusal: false), "duplicate-citation")
        let expandedGold = DocumentChunk(documentID: gold.documentID, documentTitle: gold.documentTitle, pageNumber: 2,
            ordinal: 1, title: "Other source", body: "압력은 42 psi이며 적재 전에 측정해야 합니다.", normalizedText: "")
        let expandedResult = DocumentSearchResult(chunk: expandedGold, score: 1, matchedTerms: [])
        let expandedSnippet = EvidenceSnippet(title: expandedGold.title, body: expandedGold.body, citation: expandedGold.citation, sourceChunkID: expandedGold.id)
        for (snippet, expected) in [(bound, false), (expandedSnippet, true)] {
            let crossCited = GroundedAnswer(state: .grounded, title: "Answer", summary: expandedGold.body, highlights: [],
                snippets: [snippet], confidenceLabel: "", sourceCount: 1, footerNote: "")
            try check(answerMatches(crossCited, family: family, gold: [gold, expandedGold]), "multi-gold-answer-control")
            try check(citationMatches(crossCited, results: [result, expandedResult], gold: [gold, expandedGold], refusal: false) == expected, "uncited-support")
        }
        let reversed = GroundedAnswer(state: .grounded, title: "Answer", summary: "Source", highlights: [EvidenceHighlight(category: .actionRequired, label: "Action", text: "연결하지 마십시오")], snippets: [], confidenceLabel: "", sourceCount: 1, footerNote: "")
        try check(!polarityMatches(reversed), "polarity-scorer")
        let fakeRefusal = GroundedAnswer(state: .insufficientEvidence, title: "문서 근거를 찾지 못했습니다", summary: "값은 42 psi입니다.", highlights: [], snippets: [snippet], confidenceLabel: "", sourceCount: 0, footerNote: "")
        let preview = QuestionIntentRewriteService.rewrite(query: "없는 항목")
        let validRefusal = GroundedAnswerService.answer(query: preview.originalQuery, rewrite: preview, results: [], documentCount: 1)
        try check(refusalMatches(validRefusal, rewrite: preview) && !refusalMatches(fakeRefusal, rewrite: preview), "fabricated-refusal")
        let fakeExplanation = GroundedAnswer(state: validRefusal.state, title: validRefusal.title, summary: validRefusal.summary, highlights: validRefusal.highlights, snippets: [EvidenceSnippet(title: "검색 기준", body: "압력은 42 psi입니다.", citation: "AgentDoc 질문 의도 분석")], confidenceLabel: "", sourceCount: 0, footerNote: "")
        try check(!refusalMatches(fakeExplanation, rewrite: preview), "fabricated-diagnostic")
    }

    @MainActor
    private static func backendChecks(_ backends: [(String, SQLiteDocumentSearchIndex)], populated: SQLiteDocumentSearchIndex) throws {
        let control = DocumentChunk(documentID: UUID(), documentTitle: "qualitycontrolzxq", pageNumber: 1, ordinal: 0, title: "Control", body: "Synthetic control body with a value of 42 psi.", normalizedText: "")
        let outside = DocumentChunk(documentID: UUID(), documentTitle: "qualitycontrolzxq", pageNumber: 1, ordinal: 0, title: "Control", body: "Other scoped document with a value of 84 psi.", normalizedText: "")
        defer { try? populated.removeDocument(id: control.documentID); try? populated.removeDocument(id: outside.documentID) }
        try populated.index(chunk: control); try populated.index(chunk: outside)
        for (label, index) in backends {
            let result = DocumentQuestionService.ask("qualitycontrolzxq", chunks: [control], expressionCandidates: [], index: index)
            try check(result.results.count == 1 && result.results[0].chunk.id == control.id
                && result.results[0].sourceLabel == (label == "indexed" ? "SQLite FTS" : "In-memory"), "backend-control")
        }
    }
    private nonisolated static func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    private nonisolated static func makePDF(_ pages: [String], at url: URL) throws {
        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        guard let consumer = CGDataConsumer(url: url as CFURL), let context = CGContext(consumer: consumer, mediaBox: &box, nil) else { throw QualityFailure(code: "fixture-pdf") }
        for text in pages {
            context.beginPDFPage(nil)
            // PDFKit can collapse adjacent Latin glyphs such as “ll” with the Korean font.
            let font = CTFontCreateWithName((text.allSatisfy(\.isASCII) ? "Helvetica" : "AppleSDGothicNeo-Regular") as CFString, 13, nil)
            let attributed = NSAttributedString(string: text, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font])
            let framesetter = CTFramesetterCreateWithAttributedString(attributed)
            let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: attributed.length), CGPath(rect: CGRect(x: 40, y: 50, width: 532, height: 692), transform: nil), nil)
            try check(CTFrameGetVisibleStringRange(frame).length == attributed.length, "fixture-overflow")
            CTFrameDraw(frame, context)
            context.endPDFPage()
        }
        context.closePDF()
    }
}

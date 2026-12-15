import Foundation

enum DocumentQualityStatus: String, CaseIterable, Identifiable, Sendable {
    case searchReady = "검색 가능"
    case partiallySearchable = "부분 검색 가능"
    case ocrNeeded = "OCR 필요"
    case structureReviewNeeded = "구조 보정 필요"
    case unsupported = "지원 불가"

    var id: String { rawValue }

    var iconSystemName: String {
        switch self {
        case .searchReady:
            "checkmark.seal.fill"
        case .partiallySearchable:
            "gauge.with.dots.needle.50percent"
        case .ocrNeeded:
            "text.viewfinder"
        case .structureReviewNeeded:
            "tablecells.badge.ellipsis"
        case .unsupported:
            "exclamationmark.octagon.fill"
        }
    }

    var actionTitle: String {
        switch self {
        case .searchReady:
            "바로 질문 가능"
        case .partiallySearchable:
            "검색 결과 확인"
        case .ocrNeeded:
            "OCR PDF로 다시 저장"
        case .structureReviewNeeded:
            "상세에서 구조 확인"
        case .unsupported:
            "파일 상태 확인"
        }
    }
}

struct DocumentQualityMetric: Identifiable, Sendable {
    let id = UUID()
    let title: String
    let value: String
    let footnote: String
}

struct DocumentQualityReport: Identifiable, Sendable {
    let id: UUID
    let documentTitle: String
    let status: DocumentQualityStatus
    let score: Int
    let summary: String
    let recommendedAction: String
    let reasons: [String]
    let metrics: [DocumentQualityMetric]
    let searchablePageCount: Int
    let totalPageCount: Int
    var scoreIsReadinessOnly = false

    var scoreLabel: String {
        if scoreIsReadinessOnly {
            return status == .searchReady ? "검색 준비" : "확인 필요"
        }

        return "\(score)%"
    }
}

struct DocumentQualitySummary: Sendable {
    let totalCount: Int
    let searchReadyCount: Int
    let partialCount: Int
    let ocrNeededCount: Int
    let structureReviewCount: Int
    let unsupportedCount: Int
    let averageScore: Int
    var scoreIsReadinessOnly = false

    var averageScoreLabel: String {
        if scoreIsReadinessOnly {
            return "답변 정확도 미측정"
        }

        return totalCount == 0 ? "-" : "\(averageScore)%"
    }

    var reviewCount: Int {
        partialCount + ocrNeededCount + structureReviewCount + unsupportedCount
    }

    var headline: String {
        if totalCount == 0 {
            return "검증 대기"
        }

        if reviewCount == 0 {
            return "전체 검색 가능"
        }

        return "\(reviewCount)개 검토 필요"
    }

    var summary: String {
        if totalCount == 0 {
            return "문서를 넣으면 검색 가능성, OCR 필요 여부, 구조 보정 필요 여부를 자동으로 판정합니다."
        }

        return "\(totalCount)개 문서 중 \(searchReadyCount)개는 바로 검색 가능하고, \(reviewCount)개는 품질 확인이 필요합니다."
    }
}

enum DocumentQualityAssessor {
    /// First occurrence of each identity, in input order. A host library
    /// that repeats a document, chunk, or candidate ID (the same rule
    /// search and the FTS index apply to chunk IDs) must not let the
    /// repeats inflate counts, averages, or density, or claim pages
    /// the first occurrence does not.
    private static func firstOccurrences<T>(_ values: [T], id: (T) -> UUID) -> [T] {
        var seen: Set<UUID> = []
        return values.filter { seen.insert(id($0)).inserted }
    }

    /// Whether a chunk body holds anything but whitespace. The scan
    /// stops at the first non-whitespace scalar and copies nothing:
    /// trimming to test emptiness copied the whole host-supplied
    /// body of every chunk in the report. A trimmed body is empty
    /// exactly when every scalar is whitespace, so admission is
    /// unchanged.
    private static func hasReadableBody(_ body: String) -> Bool {
        body.unicodeScalars.contains {
            !CharacterSet.whitespacesAndNewlines.contains($0)
        }
    }

    static func searchablePageCount(for document: UserDocument, chunks: [DocumentChunk]) -> Int {
        Set(firstOccurrences(chunks.filter { $0.documentID == document.id }, id: \.id).filter {
            $0.pageNumber > 0 && $0.pageNumber <= document.pageCount
                && hasReadableBody($0.body)
        }.map(\.pageNumber)).count
    }

    static func report(
        for document: UserDocument,
        chunks: [DocumentChunk],
        candidates: [ExpressionCandidate],
        storedFileExists: Bool
    ) -> DocumentQualityReport {
        // Callers may pass the whole library (the TXT path and `summary`
        // already scope by document); other documents' chunks and
        // candidates must not inflate this document's score or metrics.
        // Repeated chunk or candidate IDs count once, first occurrence
        // winning, before any sorting can change which copy that is.
        let chunks = firstOccurrences(chunks.filter { $0.documentID == document.id }, id: \.id)
        let candidates = firstOccurrences(candidates.filter { $0.documentID == document.id }, id: \.id)
        if document.isPlainText {
            return textReport(for: document, chunks: chunks, storedFileExists: storedFileExists)
        }

        // No sort: every use below is order-independent (a page set,
        // an average, counts, and emptiness), so ordering the whole
        // chunk list by page and ordinal bought nothing.
        let uniquePages = searchablePageCount(for: document, chunks: chunks)
        let pageCount = max(document.pageCount, 1)
        let pageCoverage = min(1.0, Double(uniquePages) / Double(pageCount))
        let averageChunkLength = averageBodyLength(chunks)
        let numericCandidateCount = candidates.filter { $0.kind == .numeric }.count
        let hasUsableChunkShape = averageChunkLength >= 60 && averageChunkLength <= 1_200
        let chunkDensity = Double(chunks.count) / Double(pageCount)

        var score = 0
        var reasons: [String] = []

        if storedFileExists {
            score += 10
        } else {
            reasons.append("앱 내부에 저장된 원본 파일을 찾지 못했습니다.")
        }

        if document.hasSearchableText {
            score += 25
        } else {
            reasons.append("선택 가능한 텍스트 레이어가 부족합니다.")
        }

        if chunks.isEmpty == false {
            score += 25
        } else {
            reasons.append("검색 색인에 넣을 텍스트 청크가 없습니다.")
        }

        score += Int(pageCoverage * 20)

        if hasUsableChunkShape {
            score += 10
        } else if chunks.isEmpty == false {
            reasons.append("청크 길이가 너무 짧거나 길어 표/단 구성 문서일 수 있습니다.")
        }

        if candidates.isEmpty == false {
            score += 5
        } else if chunks.isEmpty == false {
            reasons.append("자동 표현 후보가 적어 자연어 검색 확장이 제한될 수 있습니다.")
        }

        if numericCandidateCount > 0 {
            score += 5
        }

        if document.processingState == .reviewNeeded {
            score -= 15
        }

        if document.pageCount >= 250 && pageCoverage < 0.7 {
            score -= 12
            reasons.append("큰 PDF인데 현재 청크가 전체 페이지를 충분히 덮지 못합니다. 재처리 후 검색 범위를 다시 확인하세요.")
        } else if document.pageCount >= 250 {
            reasons.append("큰 PDF라 가져오기/재처리 시간과 UI 응답성을 실제 기기에서 확인해야 합니다.")
        }

        if pageCoverage < 1 && chunks.isEmpty == false {
            reasons.append("검색 문단이 없는 페이지는 답변에 사용할 수 없습니다.")
        }

        if chunkDensity > 12 {
            score -= 8
            reasons.append("페이지당 청크가 지나치게 많아 표나 조각난 레이아웃일 가능성이 있습니다.")
        }

        score = min(100, max(0, score))

        let status = status(
            document: document,
            chunks: chunks,
            storedFileExists: storedFileExists,
            pageCoverage: pageCoverage,
            averageChunkLength: averageChunkLength,
            score: score
        )

        if reasons.isEmpty {
            reasons.append("텍스트, 청크, 표현 후보가 균형 있게 준비되어 있습니다.")
        }

        return DocumentQualityReport(
            id: document.id,
            documentTitle: document.title,
            status: status,
            score: score,
            summary: summary(for: status, score: score, pageCoverage: pageCoverage),
            recommendedAction: recommendedAction(for: status),
            reasons: reasons,
            metrics: [
                DocumentQualityMetric(title: "신뢰도", value: "\(score)%", footnote: status.rawValue),
                DocumentQualityMetric(title: "페이지", value: "\(uniquePages)/\(pageCount)", footnote: "텍스트 감지"),
                DocumentQualityMetric(title: "청크", value: "\(chunks.count)", footnote: averageChunkLength == 0 ? "없음" : "평균 \(averageChunkLength)자"),
                DocumentQualityMetric(title: "표현", value: "\(candidates.count)", footnote: numericCandidateCount == 0 ? "후보" : "수치 \(numericCandidateCount)")
            ],
            searchablePageCount: uniquePages,
            totalPageCount: max(document.pageCount, 0)
        )
    }

    static func summary(
        documents: [UserDocument],
        chunks: [DocumentChunk],
        candidates: [ExpressionCandidate]
    ) -> DocumentQualitySummary {
        // A repeated document ID is one document, not two: count and
        // average each identity once, first occurrence winning.
        let documents = firstOccurrences(documents, id: \.id)
        // Group once instead of rescanning every chunk and candidate
        // for each document; candidates without a document are excluded,
        // as the previous per-document filter excluded them.
        let chunksByDocument = Dictionary(grouping: chunks, by: \.documentID)
        var candidatesByDocument: [UUID: [ExpressionCandidate]] = [:]
        for candidate in candidates {
            if let documentID = candidate.documentID {
                candidatesByDocument[documentID, default: []].append(candidate)
            }
        }
        let reports = documents.map { document in
            report(
                for: document,
                chunks: chunksByDocument[document.id] ?? [],
                candidates: candidatesByDocument[document.id] ?? [],
                storedFileExists: DocumentImportService.storedFileExists(named: document.storedFilename)
            )
        }

        guard reports.isEmpty == false else {
            return DocumentQualitySummary(
                totalCount: 0,
                searchReadyCount: 0,
                partialCount: 0,
                ocrNeededCount: 0,
                structureReviewCount: 0,
                unsupportedCount: 0,
                averageScore: 0
            )
        }

        let scoredReports = zip(documents, reports).compactMap { document, report in
            document.isPlainText ? nil : report
        }

        return DocumentQualitySummary(
            totalCount: reports.count,
            searchReadyCount: reports.filter { $0.status == .searchReady }.count,
            partialCount: reports.filter { $0.status == .partiallySearchable }.count,
            ocrNeededCount: reports.filter { $0.status == .ocrNeeded }.count,
            structureReviewCount: reports.filter { $0.status == .structureReviewNeeded }.count,
            unsupportedCount: reports.filter { $0.status == .unsupported }.count,
            averageScore: scoredReports.isEmpty ? 0 : scoredReports.map(\.score).reduce(0, +) / scoredReports.count,
            scoreIsReadinessOnly: scoredReports.count != reports.count
        )
    }

    /// TXT readiness checks storage and citation metadata only. It is not a
    /// percentage estimate of answer correctness, table parsing, or coverage.
    private static func textReport(
        for document: UserDocument,
        chunks: [DocumentChunk],
        storedFileExists: Bool
    ) -> DocumentQualityReport {
        let documentChunks = chunks.filter { $0.documentID == document.id }
        let traceableChunks = documentChunks.filter { chunk in
            guard let start = chunk.sourceLineStart, let end = chunk.sourceLineEnd else {
                return false
            }

            return chunk.pageNumber == 0 && start > 0 && end >= start
                && hasReadableBody(chunk.body)
        }
        var reasons: [String] = []
        if !storedFileExists {
            reasons.append("앱 내부에 저장된 원본 파일을 찾지 못했습니다.")
        }
        if !document.hasSearchableText || documentChunks.isEmpty {
            reasons.append("검색 색인에 넣을 텍스트 청크가 없습니다.")
        }
        if traceableChunks.count != documentChunks.count || document.pageCount != 0 {
            reasons.append("원문 줄 범위가 누락되었거나 유효하지 않습니다. 다시 가져와 주세요.")
        }
        if document.processingState != .ready {
            reasons.append("텍스트 원문과 줄 범위를 확인한 뒤 다시 가져와 주세요.")
        }

        let status: DocumentQualityStatus
        if !storedFileExists {
            status = .unsupported
        } else if document.hasSearchableText && !documentChunks.isEmpty
            && traceableChunks.count == documentChunks.count && document.pageCount == 0
            && document.processingState == .ready {
            status = .searchReady
        } else {
            status = .partiallySearchable
        }

        let summary = status == .searchReady
            ? "TXT 원문과 줄 범위가 준비되었습니다. 중요한 내용은 원문을 확인하세요."
            : "텍스트 원문과 줄 범위를 확인한 뒤 다시 가져와 주세요."
        if reasons.isEmpty {
            reasons.append(summary)
        }

        return DocumentQualityReport(
            id: document.id,
            documentTitle: document.title,
            status: status,
            score: 0, // Unmeasured; TXT uses a status label and is excluded from the PDF readiness average.
            summary: summary,
            recommendedAction: status == .searchReady
                ? "원문 줄 범위를 확인하며 질문해 보세요."
                : "텍스트 원문과 줄 범위를 확인한 뒤 다시 가져와 주세요.",
            reasons: reasons,
            metrics: [
                DocumentQualityMetric(title: "준비 상태", value: status == .searchReady ? "검색 준비" : "확인 필요", footnote: "답변 정확도 미측정"),
                DocumentQualityMetric(title: "원문", value: storedFileExists ? "보관됨" : "없음", footnote: "텍스트 문서"),
                DocumentQualityMetric(title: "줄 범위", value: "\(traceableChunks.count)/\(documentChunks.count)", footnote: "범위 정보"),
                DocumentQualityMetric(title: "청크", value: "\(documentChunks.count)", footnote: "검색 문단")
            ],
            searchablePageCount: 0,
            totalPageCount: 0,
            scoreIsReadinessOnly: true
        )
    }

    private static func status(
        document: UserDocument,
        chunks: [DocumentChunk],
        storedFileExists: Bool,
        pageCoverage: Double,
        averageChunkLength: Int,
        score: Int
    ) -> DocumentQualityStatus {
        if storedFileExists == false {
            return .unsupported
        }

        if document.hasSearchableText == false || chunks.isEmpty {
            return .ocrNeeded
        }

        if averageChunkLength > 1_200 || pageCoverage < 0.18 {
            return .structureReviewNeeded
        }

        // A readiness score cannot certify pages without searchable passages.
        if pageCoverage < 1 {
            return .partiallySearchable
        }

        if score >= 75 {
            return .searchReady
        }

        if score >= 45 {
            return .partiallySearchable
        }

        return .structureReviewNeeded
    }

    private static func averageBodyLength(_ chunks: [DocumentChunk]) -> Int {
        guard chunks.isEmpty == false else {
            return 0
        }

        // Accumulate as Double: summing body lengths as Int traps on
        // overflow for a host library with many oversized chunks.
        let total = chunks.reduce(0.0) { $0 + Double($1.body.count) }
        return Int(min(total / Double(chunks.count), 1_000_000_000))
    }

    private static func summary(
        for status: DocumentQualityStatus,
        score: Int,
        pageCoverage: Double
    ) -> String {
        let coveragePercent = Int(pageCoverage * 100)

        switch status {
        case .searchReady:
            return "검색 신뢰도 \(score)%입니다. 페이지 텍스트 감지율은 약 \(coveragePercent)%로 질문에 바로 사용할 수 있습니다."
        case .partiallySearchable:
            return "검색은 가능하지만 일부 문맥이 빠질 수 있습니다. 중요한 질문은 참고한 내용을 함께 확인하세요."
        case .ocrNeeded:
            return "PDF는 보관됐지만 텍스트가 부족합니다. OCR 처리된 PDF로 다시 저장하면 검색 품질이 올라갑니다."
        case .structureReviewNeeded:
            return "텍스트는 있지만 표, 2단 레이아웃, 긴 청크 때문에 구조 보정이 필요할 수 있습니다."
        case .unsupported:
            return "원본 파일 누락, 손상, 암호화 등으로 안정적인 재처리와 검색을 보장하기 어렵습니다."
        }
    }

    private static func recommendedAction(for status: DocumentQualityStatus) -> String {
        switch status {
        case .searchReady:
            return "도우미 탭에서 자연어로 질문해보세요."
        case .partiallySearchable:
            return "검색 결과의 참고한 내용을 확인하고, 필요하면 문서를 재처리하세요."
        case .ocrNeeded:
            return "Files 또는 스캔 앱에서 OCR PDF로 변환한 뒤 다시 가져오세요."
        case .structureReviewNeeded:
            return "상세 화면의 청크를 확인하고 원본 PDF 다시 구조화를 실행하세요."
        case .unsupported:
            return "암호 해제, 파일 복구, 원본 PDF 재가져오기가 필요합니다."
        }
    }
}

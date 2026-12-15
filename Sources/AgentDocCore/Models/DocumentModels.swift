import Foundation

/// Opt-in, process-local timings. No query, source, title or identifier fields.
@MainActor
final class SearchPhaseTrace {
    enum Phase: String, CaseIterable {
        case rewrite, index, terms, corpus, rarity, ranking, answer
    }

    private(set) var milliseconds: [String: Double] = [:]

    func start() -> ContinuousClock.Instant { ContinuousClock.now }

    func record(_ phase: Phase, since start: ContinuousClock.Instant?) {
        guard let start else { return }
        let duration = start.duration(to: .now).components
        milliseconds[phase.rawValue, default: 0] += Double(duration.seconds) * 1_000
            + Double(duration.attoseconds) / 1_000_000_000_000_000
    }
}

public enum AgentDocDocumentCategory: String, CaseIterable, Identifiable, Sendable {
    case vehicle = "차량"
    case appliance = "가전"
    case device = "전자기기"
    case warranty = "보증서"
    case housing = "설치/주거"
    case other = "기타"

    public var id: String { rawValue }

    public var iconSystemName: String {
        switch self {
        case .vehicle:
            "car.fill"
        case .appliance:
            "fanblades.fill"
        case .device:
            "ipad.and.iphone"
        case .warranty:
            "checkmark.seal.fill"
        case .housing:
            "house.fill"
        case .other:
            "doc.fill"
        }
    }

    public nonisolated static func inferred(from title: String) -> Self {
        let normalized = title.lowercased()

        func containsAny(_ keywords: [String]) -> Bool {
            keywords.contains { normalized.contains($0) }
        }

        // Latin keywords must stand as words (an optional plural "s" and a
        // trailing digit, as in a model name, are allowed). Substring
        // matching filed "device" and "everyday" under vehicle via "ev",
        // and "card" or "care" via "car". Korean keywords keep substring
        // matching because they attach to neighbouring syllables.
        func containsLatinWord(_ word: String) -> Bool {
            func isASCIILetter(_ character: Character) -> Bool {
                guard character.unicodeScalars.count == 1,
                      let scalar = character.unicodeScalars.first else { return false }
                return (97...122).contains(scalar.value)
            }

            var searchStart = normalized.startIndex
            while let range = normalized.range(of: word, range: searchStart..<normalized.endIndex) {
                let beforeIsBoundary = range.lowerBound == normalized.startIndex
                    || !isASCIILetter(normalized[normalized.index(before: range.lowerBound)])
                var afterIndex = range.upperBound
                if afterIndex < normalized.endIndex, normalized[afterIndex] == "s" {
                    afterIndex = normalized.index(after: afterIndex)
                }
                let afterIsBoundary = afterIndex == normalized.endIndex
                    || !isASCIILetter(normalized[afterIndex])
                if beforeIsBoundary && afterIsBoundary { return true }
                searchStart = normalized.index(after: range.lowerBound)
            }
            return false
        }

        if containsAny(["보증"]) || containsLatinWord("warranty") {
            return .warranty
        }

        if containsAny(["차량", "자동차"])
            || containsLatinWord("vehicle")
            || containsLatinWord("car")
            || containsLatinWord("ev") {
            return .vehicle
        }

        if containsAny(["필터", "공기청정", "정수기", "냉장고", "에어컨"]) {
            return .appliance
        }

        if containsAny(["설치", "배관", "전원", "주거"]) {
            return .housing
        }

        if containsAny(["스펙", "태블릿", "노트북"])
            || containsLatinWord("spec")
            || containsLatinWord("device") {
            return .device
        }

        // A generic manual with no more specific signal keeps the legacy
        // vehicle filing, but it no longer overrides the categories above:
        // a refrigerator or tablet manual is not a vehicle document.
        if containsAny(["매뉴얼", "설명서"]) {
            return .vehicle
        }

        return .other
    }
}

public enum DocumentProcessingState: String, CaseIterable, Sendable {
    case ready = "준비 완료"
    case structuring = "구조화 중"
    case reviewNeeded = "검토 필요"

    public var badgeLabel: String { rawValue }
}

public enum HighlightCategory: String, CaseIterable, Identifiable, Sendable {
    case warning = "경고"
    case metric = "수치"
    case actionRequired = "해야 함"
    case actionForbidden = "하지 말 것"
    case condition = "조건"
    case reference = "참고"

    public var id: String { rawValue }
}

public enum ExpressionCandidateKind: String, CaseIterable, Sendable {
    case term = "핵심 표현"
    case numeric = "수치 표현"
    case english = "영문 표현"
    case phrase = "복합 표현"

    public var badgeLabel: String { rawValue }
}

public struct UserDocument: Identifiable, Sendable {
    public var id: UUID
    public var title: String
    public var categoryRaw: String
    public var pageCount: Int
    public var sourceFormat: String
    public var processingStateRaw: String
    public var addedAt: Date
    public var note: String?
    public var storedFilename: String
    public var hasSearchableText: Bool

    public init(
        id: UUID = UUID(),
        title: String,
        categoryRaw: String,
        pageCount: Int,
        sourceFormat: String,
        processingStateRaw: String,
        addedAt: Date = .now,
        note: String? = nil,
        storedFilename: String,
        hasSearchableText: Bool
    ) {
        self.id = id
        self.title = title
        self.categoryRaw = categoryRaw
        self.pageCount = pageCount
        self.sourceFormat = sourceFormat
        self.processingStateRaw = processingStateRaw
        self.addedAt = addedAt
        self.note = note
        self.storedFilename = storedFilename
        self.hasSearchableText = hasSearchableText
    }
}

extension UserDocument {
    public var isPlainText: Bool {
        // ASCII case-insensitive "TXT" decided from at most four
        // bytes, instead of uppercasing the whole host-supplied
        // format string on every call: only ASCII t/x uppercase to
        // T/X, so the bounded check admits exactly the same values.
        var bytes = sourceFormat.utf8.makeIterator()
        guard let first = bytes.next(), let second = bytes.next(),
              let third = bytes.next(), bytes.next() == nil else { return false }
        return (first == 0x54 || first == 0x74)
            && (second == 0x58 || second == 0x78)
            && (third == 0x54 || third == 0x74)
    }
    public var extentLabel: String { isPlainText ? "TXT" : "\(pageCount)p" }

    public var category: AgentDocDocumentCategory {
        get { AgentDocDocumentCategory(rawValue: categoryRaw) ?? .other }
        set { categoryRaw = newValue.rawValue }
    }

    public var processingState: DocumentProcessingState {
        get { DocumentProcessingState(rawValue: processingStateRaw) ?? .reviewNeeded }
        set { processingStateRaw = newValue.rawValue }
    }

    public var needsReview: Bool {
        processingState == .reviewNeeded || hasSearchableText == false
    }

    public var isSearchReady: Bool {
        processingState == .ready && hasSearchableText
    }

    public var detailSummary: String {
        if let note, note.isEmpty == false {
            return note
        }

        if isPlainText { return isSearchReady ? "TXT 원문과 줄 범위가 준비되었습니다. 중요한 내용은 원문을 확인하세요." : "텍스트와 줄 범위를 다시 확인해 주세요." }

        if isSearchReady {
            return "텍스트 레이어가 확인되어 바로 검색할 수 있는 PDF입니다."
        }

        return "검색 가능한 텍스트가 부족해 OCR 또는 수동 검토가 필요한 PDF입니다."
    }

    public var reviewReason: String {
        if isPlainText { return "TXT의 UTF-8 텍스트와 검색 문단을 확인해 주세요." }
        if hasSearchableText == false {
            return "선택 가능한 텍스트가 거의 없어 스캔 PDF일 가능성이 높습니다."
        }

        return "텍스트는 일부 감지됐지만 검색 가능한 청크가 충분히 만들어지지 않았습니다."
    }

    public var nextActionLabel: String {
        needsReview ? "검토 상태 보기" : "상세 구조 보기"
    }
}

public struct DocumentChunk: Identifiable, Sendable {
    public var id: UUID
    public var documentID: UUID
    public var documentTitle: String
    public var pageNumber: Int
    public var ordinal: Int
    public var title: String
    public var body: String
    public var normalizedText: String
    // Optional additive location metadata; nil preserves existing PDF stores.
    public var sourceLineStart: Int? = nil
    public var sourceLineEnd: Int? = nil
    public var createdAt: Date

    public init(
        id: UUID = UUID(),
        documentID: UUID,
        documentTitle: String,
        pageNumber: Int,
        ordinal: Int,
        title: String,
        body: String,
        normalizedText: String,
        sourceLineStart: Int? = nil,
        sourceLineEnd: Int? = nil,
        createdAt: Date = .now
    ) {
        self.id = id
        self.documentID = documentID
        self.documentTitle = documentTitle
        self.pageNumber = pageNumber
        self.ordinal = ordinal
        self.title = title
        self.body = body
        self.normalizedText = normalizedText
        self.sourceLineStart = sourceLineStart
        self.sourceLineEnd = sourceLineEnd
        self.createdAt = createdAt
    }
}

extension DocumentChunk {
    public var isTextSource: Bool { pageNumber == 0 }

    public var sourceLineRange: ClosedRange<Int>? {
        guard pageNumber == 0, let start = sourceLineStart, let end = sourceLineEnd,
              start > 0, end >= start, end <= 100_000 else { return nil }
        return start...end
    }

    public var locationLabel: String {
        if let range = sourceLineRange { return "줄 \(range.lowerBound)–\(range.upperBound)" }
        return pageNumber > 0 ? "p.\(pageNumber)" : "위치 확인 필요"
    }

    public var citation: String { "\(documentTitle) · \(locationLabel)" }

    public var shortBody: String {
        // Decide from a bounded prefix: `body.count` walks the whole
        // body, and a host chunk can be far larger than the snippet.
        // Expression-candidate generation asks for this once per new
        // candidate, so the unbounded count made a large chunk
        // quadratic in its distinct tokens.
        let head = body.prefix(221)
        guard head.count > 220 else {
            return body
        }

        return String(head.prefix(220)) + "..."
    }
}

public struct ExpressionCandidate: Identifiable, Sendable {
    public var id: UUID
    public var documentID: UUID?
    public var documentTitle: String
    public var expression: String
    public var normalizedExpression: String
    public var kindRaw: String
    public var frequency: Int
    public var examplePageNumber: Int
    public var exampleSnippet: String
    public var createdAt: Date

    public init(
        id: UUID = UUID(),
        documentID: UUID?,
        documentTitle: String,
        expression: String,
        normalizedExpression: String,
        kindRaw: String,
        frequency: Int,
        examplePageNumber: Int,
        exampleSnippet: String,
        createdAt: Date = .now
    ) {
        self.id = id
        self.documentID = documentID
        self.documentTitle = documentTitle
        self.expression = expression
        self.normalizedExpression = normalizedExpression
        self.kindRaw = kindRaw
        self.frequency = frequency
        self.examplePageNumber = examplePageNumber
        self.exampleSnippet = exampleSnippet
        self.createdAt = createdAt
    }
}

extension ExpressionCandidate {
    public var kind: ExpressionCandidateKind {
        get { ExpressionCandidateKind(rawValue: kindRaw) ?? .term }
        set { kindRaw = newValue.rawValue }
    }
}

public struct SavedQuestion: Identifiable, Sendable {
    public var id: UUID
    public var query: String
    public var normalizedQuery: String
    public var createdAt: Date

    public init(
        id: UUID = UUID(),
        query: String,
        normalizedQuery: String,
        createdAt: Date = .now
    ) {
        self.id = id
        self.query = query
        self.normalizedQuery = normalizedQuery
        self.createdAt = createdAt
    }
}

public struct LibraryMetric: Identifiable {
    public let id = UUID()
    public let title: String
    public let value: String
    public let footnote: String
}

public struct DocumentPreview: Identifiable {
    public let id = UUID()
    public let title: String
    public let category: AgentDocDocumentCategory
    public let pageCount: Int
    public let format: String
    public let processingState: DocumentProcessingState
    public let summary: String
}

public struct CategorySummary: Identifiable {
    public let id = UUID()
    public let category: AgentDocDocumentCategory
    public let count: Int
}

public struct QueryRewritePreview: Sendable {
    public let originalQuery: String
    public let requestQuery: String
    public let backgroundText: [String]
    public let excludedTerms: [String]
    public let attributeTerms: [String]
    public let surfaceTerms: [String]
    public let modelTerms: [String]
    public let normalizedQuery: String
    public let intentLabel: String
    public let primaryTerms: [String]
    public let expandedTerms: [String]
    public let requiredTerms: [String]
    public let avoidTerms: [String]
    public let detectedSignals: [String]
    public let providerLabel: String
    public let confidencePercent: Int
    public let explanation: String

    public nonisolated init(
        originalQuery: String,
        normalizedQuery: String,
        intentLabel: String,
        primaryTerms: [String],
        expandedTerms: [String] = [],
        requiredTerms: [String] = [],
        avoidTerms: [String] = [],
        detectedSignals: [String] = [],
        providerLabel: String = "Local rules",
        confidencePercent: Int = 50,
        explanation: String = "질문을 검색용 표현으로 정리했습니다.",
        requestQuery: String? = nil,
        backgroundText: [String] = [],
        excludedTerms: [String] = [],
        attributeTerms: [String] = [],
        surfaceTerms: [String] = [],
        modelTerms: [String] = []
    ) {
        // Search cost grows with these lists: every expanded, model,
        // required, and avoid term is tested against every chunk, the
        // expanded terms also build the FTS match query, and each
        // expanded term is looked up in the attribute/primary/surface
        // lists. The rewrite caps its own output (16 primary, 28
        // expanded, 10 required, 8 avoid, 6 signals, 16 surface), so a
        // host-supplied preview is held to the same bounds instead of
        // letting one oversized list make every question quadratic in
        // its length; attribute, model, background, and excluded terms
        // get the primary cap. Order is preserved, so the terms the
        // rewrite would have kept are the ones that survive.
        //
        // Term length is bounded too: the count caps alone left one
        // term of any length to be normalized, copied into context
        // keys and the FTS query, and scanned against every chunk
        // (model matching tokenized it per chunk before its own cap
        // could refuse it). Generated terms stay far below 64
        // characters (candidates at most 24, model terms at most 20,
        // background/excluded phrases are short fixed shapes), so a
        // longer entry is dropped whole — never truncated, which
        // could invent a match the host did not ask for. The count
        // cap applies first, so the initializer never scans past it
        // looking for replacements, and each length check reads a
        // bounded prefix instead of walking the entry.
        func boundedTerms(_ terms: [String], limit: Int) -> [String] {
            terms.prefix(limit).filter { $0.prefix(65).count <= 64 }
        }
        self.originalQuery = originalQuery
        self.requestQuery = requestQuery ?? originalQuery
        self.backgroundText = boundedTerms(backgroundText, limit: 16)
        self.excludedTerms = boundedTerms(excludedTerms, limit: 16)
        self.attributeTerms = boundedTerms(attributeTerms, limit: 16)
        self.surfaceTerms = boundedTerms(surfaceTerms, limit: 16)
        self.modelTerms = boundedTerms(modelTerms, limit: 16)
        self.normalizedQuery = normalizedQuery
        self.intentLabel = intentLabel
        let cappedPrimaryTerms = boundedTerms(primaryTerms, limit: 16)
        self.primaryTerms = cappedPrimaryTerms
        let cappedExpandedTerms = boundedTerms(expandedTerms, limit: 28)
        self.expandedTerms = cappedExpandedTerms.isEmpty
            ? cappedPrimaryTerms
            : cappedExpandedTerms
        self.requiredTerms = boundedTerms(requiredTerms, limit: 10)
        self.avoidTerms = boundedTerms(avoidTerms, limit: 8)
        self.detectedSignals = boundedTerms(detectedSignals, limit: 6)
        self.providerLabel = providerLabel
        // A percent outside 0...100 would render as-is in
        // `confidenceLabel` and in every answer that carries it.
        self.confidencePercent = min(max(confidencePercent, 0), 100)
        self.explanation = explanation
    }

    public var confidenceLabel: String {
        "\(confidencePercent)%"
    }
}

public struct EvidenceHighlight: Identifiable, Sendable {
    public let id = UUID()
    public let category: HighlightCategory
    public let label: String
    public let text: String
}

public struct EvidenceSnippet: Identifiable, Sendable {
    public let id = UUID()
    public let title: String
    public let body: String
    public let citation: String
    public var sourceChunkID: UUID? = nil
}

public struct AssistantResponsePreview {
    public let title: String
    public let summary: String
    public let rewrite: QueryRewritePreview
    public let highlights: [EvidenceHighlight]
    public let snippets: [EvidenceSnippet]
}

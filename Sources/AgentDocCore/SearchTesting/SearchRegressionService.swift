import Foundation

struct SearchRegressionCase: Identifiable {
    let id: String
    let query: String
    let expectedTerms: [String]
    let avoidTopResultTerms: [String]
    let category: String
    let note: String

    init(
        id: String,
        query: String,
        expectedTerms: [String],
        avoidTopResultTerms: [String] = [],
        category: String,
        note: String
    ) {
        self.id = id
        self.query = query
        self.expectedTerms = expectedTerms
        self.avoidTopResultTerms = avoidTopResultTerms
        self.category = category
        self.note = note
    }
}

struct SearchRegressionResult: Identifiable {
    let id = UUID()
    let testCase: SearchRegressionCase
    let rewritePreview: QueryRewritePreview
    let results: [DocumentSearchResult]
    let matchedExpectedTerms: [String]
    let blockedTopResultTerms: [String]

    // The verdict is computed once, here: as computed properties,
    // `matchedExpectedTerms` and `blockedTopResultTerms` rebuilt and
    // re-normalized every result's title and body on each access,
    // and `didPass`, `statusSummary`, and the summary each read them
    // again, so one verdict paid the full normalization several
    // times over. Each result's text is normalized once; the
    // all-results haystack joins those strings and the top-result
    // haystack is the first of them, exactly the strings the
    // per-access form built.
    init(testCase: SearchRegressionCase,
         rewritePreview: QueryRewritePreview,
         results: [DocumentSearchResult]) {
        self.testCase = testCase
        self.rewritePreview = rewritePreview
        self.results = results
        let normalizedTexts = results.map(Self.normalizedText(for:))
        matchedExpectedTerms = Self.terms(
            testCase.expectedTerms,
            matching: normalizedTexts.joined(separator: " "))
        blockedTopResultTerms = normalizedTexts.first.map {
            Self.terms(testCase.avoidTopResultTerms, matching: $0)
        } ?? []
    }

    var topResult: DocumentSearchResult? {
        results.first
    }

    // A term that normalizes to nothing (punctuation, symbols, jamo)
    // must not match: every string contains the empty string, so such
    // an expected term would pass vacuously and such an avoid term
    // would block every top result.
    private static func terms(_ terms: [String], matching haystack: String) -> [String] {
        terms.filter { term in
            let normalized = SearchTextNormalizer.normalize(term)
            return normalized.isEmpty == false && matches(normalized, in: haystack)
        }
    }

    // Substring matching alone lets an ASCII term match inside a
    // longer number or word: expected `350` passed on `1350` or
    // `3500`, `wheel` on `wheelchair`, and avoid `psi` blocked on
    // `psig`. A digit edge must not sit inside a longer digit run
    // and a Latin-letter edge must not sit inside a longer Latin
    // word, while the other kind may adjoin it, so `350` and `kw`
    // both still match `350kw`. Hangul edges stay unrestricted:
    // particles attach directly (`공기압` in `공기압은`), and the
    // standard cases rely on that.
    private static func matches(_ term: String, in haystack: String) -> Bool {
        var searchStart = haystack.startIndex
        while let range = haystack.range(of: term, range: searchStart..<haystack.endIndex) {
            if hasValidEdges(range, term: term, in: haystack) { return true }
            searchStart = haystack.index(after: range.lowerBound)
        }
        return false
    }

    private static func hasValidEdges(_ range: Range<String.Index>, term: String,
                               in haystack: String) -> Bool {
        guard let first = term.first, let last = term.last else { return false }
        if range.lowerBound > haystack.startIndex {
            let before = haystack[haystack.index(before: range.lowerBound)]
            if first.isASCII, before.isASCII,
               (first.isNumber && before.isNumber) || (first.isLetter && before.isLetter) {
                return false
            }
        }
        if range.upperBound < haystack.endIndex {
            let after = haystack[range.upperBound]
            if last.isASCII, after.isASCII,
               (last.isNumber && after.isNumber) || (last.isLetter && after.isLetter) {
                return false
            }
        }
        return true
    }

    var didPass: Bool {
        results.isEmpty == false
            && matchedExpectedTerms.isEmpty == false
            && blockedTopResultTerms.isEmpty
    }

    var statusLabel: String {
        didPass ? "PASS" : "CHECK"
    }

    var statusSummary: String {
        if results.isEmpty {
            return "검색 결과 없음"
        }

        if matchedExpectedTerms.isEmpty {
            return "기대 키워드 불일치"
        }

        if blockedTopResultTerms.isEmpty == false {
            return "상위 결과 문맥 확인 필요"
        }

        return "기대 문맥 확인"
    }

    private static func normalizedText(for result: DocumentSearchResult) -> String {
        SearchTextNormalizer.normalize([
            result.chunk.documentTitle,
            result.chunk.title,
            result.chunk.body,
            result.chunk.normalizedText,
            result.matchedTerms.joined(separator: " ")
        ].joined(separator: " "))
    }
}

struct SearchRegressionSummary {
    let totalCount: Int
    let passedCount: Int
    let checkCount: Int

    init(results: [SearchRegressionResult]) {
        totalCount = results.count
        passedCount = results.filter(\.didPass).count
        checkCount = totalCount - passedCount
    }

    var passRateLabel: String {
        guard totalCount > 0 else {
            return "0%"
        }

        return "\(Int((Double(passedCount) / Double(totalCount)) * 100))%"
    }
}

enum SearchRegressionService {
    static let standardCases: [SearchRegressionCase] = [
        SearchRegressionCase(
            id: "wheel-spec",
            query: "바퀴 규격 찾아줘",
            expectedTerms: ["바퀴", "타이어", "휠", "wheel"],
            category: "동의어",
            note: "`바퀴`라는 생활 표현이 문서의 `타이어/휠` 표현으로 연결되는지 확인합니다."
        ),
        SearchRegressionCase(
            id: "tire-pressure",
            query: "타이어 공기압은 얼마야?",
            expectedTerms: ["타이어", "공기압", "psi", "kpa"],
            category: "수치",
            note: "수치형 스펙 질문이 압력/단위 문맥으로 연결되는지 확인합니다."
        ),
        SearchRegressionCase(
            id: "battery-dead-short",
            query: "방전됐는데 어쩌지?",
            expectedTerms: ["방전", "배터리", "전원"],
            category: "문제 해결",
            note: "구어체 상황 설명에서 핵심 문제 키워드를 찾는지 확인합니다."
        ),
        SearchRegressionCase(
            id: "battery-dead-long",
            query: "방전될 때 어떻게 해야 해?",
            expectedTerms: ["방전", "배터리", "전원"],
            category: "문장형 질문",
            note: "조사와 어미가 붙은 자연어도 같은 의도로 정규화되는지 확인합니다."
        ),
        SearchRegressionCase(
            id: "warranty-period",
            query: "보증 기간이 어떻게 돼?",
            expectedTerms: ["보증", "무상", "기간", "warranty"],
            category: "정책",
            note: "기간/정책성 질문이 보증 문맥으로 연결되는지 확인합니다."
        ),
        SearchRegressionCase(
            id: "filter-cycle",
            query: "필터 교체 주기 알려줘",
            expectedTerms: ["필터", "교체", "청소", "filter"],
            category: "절차",
            note: "교체/관리 주기 질문이 유지관리 문맥으로 연결되는지 확인합니다."
        ),
        SearchRegressionCase(
            id: "charging-speed",
            query: "충전 속도 알려줘",
            expectedTerms: ["충전", "급속", "완속", "charging"],
            avoidTopResultTerms: ["타이어", "휠", "공기압"],
            category: "문맥 분리",
            note: "`속도` 때문에 타이어 속도 등급으로 새지 않는지 확인합니다."
        ),
        SearchRegressionCase(
            id: "charging-numeric",
            query: "350kW 충전이면 얼마나 걸려?",
            expectedTerms: ["350", "kw", "충전", "급속"],
            avoidTopResultTerms: ["타이어", "휠", "공기압"],
            category: "수치",
            note: "수치와 단위가 포함된 질문이 충전 문맥으로 연결되는지 확인합니다."
        ),
        SearchRegressionCase(
            id: "install-caution",
            query: "설치할 때 주의할 점 있어?",
            expectedTerms: ["설치", "주의", "장착", "연결"],
            category: "주의",
            note: "행동 전 확인 질문이 주의/설치 문맥으로 연결되는지 확인합니다."
        )
    ]

    // MainActor because search shares DocumentSearchService's cached corpus
    // statistics, which are MainActor-isolated. The SQLite index itself
    // opens a fresh connection per call and holds no shared mutable state.
    @MainActor static func run(
        chunks: [DocumentChunk],
        limit: Int = 5
    ) -> [SearchRegressionResult] {
        standardCases.map { testCase in
            SearchRegressionResult(
                testCase: testCase,
                rewritePreview: DocumentSearchService.rewritePreview(for: testCase.query),
                results: chunks.isEmpty
                    ? []
                    : SQLiteDocumentSearchIndex.shared.search(
                        query: testCase.query,
                        in: chunks,
                        limit: limit
                    )
            )
        }
    }
}

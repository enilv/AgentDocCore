import Foundation

nonisolated struct ExpressionCandidatePayload: Sendable {
    let documentID: UUID?
    let documentTitle: String
    let expression: String
    let normalizedExpression: String
    let kind: ExpressionCandidateKind
    let frequency: Int
    let examplePageNumber: Int
    let exampleSnippet: String
}

nonisolated enum ExpressionCandidateService {
    /// Upper bound on distinct candidates held while scanning a document.
    /// A crafted document can contain millions of distinct tokens and
    /// phrases; without a bound, candidate generation (which runs during
    /// import) would grow memory with the document instead of with the
    /// 36 candidates actually kept. Once the bound is reached, known
    /// candidates still gain frequency, but new distinct expressions are
    /// dropped, so the result stays deterministic for a given input.
    static let maxCandidateCount = 20_000

    nonisolated private static let stopwords: Set<String> = [
        "그리고", "또는", "또한", "대한", "관련", "경우", "사용", "확인", "문서", "내용",
        "에서", "으로", "에게", "까지", "부터", "하면", "한다", "합니다", "있습니다",
        "this", "that", "with", "from", "your", "document", "manual", "page"
    ]

    static func generate(
        from chunks: [DocumentChunk],
        limit: Int = 36
    ) -> [ExpressionCandidatePayload] {
        (try? generateCancellable(from: chunks, limit: limit)) ?? []
    }

    static func generateCancellable(from chunks: [DocumentChunk], limit: Int = 36) throws -> [ExpressionCandidatePayload] {
        // `prefix(_:)` traps on a negative limit; a non-positive limit
        // asks for no candidates, so do no scanning work at all.
        guard limit > 0 else { return [] }

        var accumulator: [String: CandidateAccumulator] = [:]
        // Compile the numeric patterns once per scan, not once per chunk:
        // a text import can hold 20,000 chunks.
        let numericExpressions = numericPatterns.compactMap {
            try? NSRegularExpression(pattern: $0, options: [.caseInsensitive])
        }

        for chunk in chunks {
            try Task.checkCancellation()
            // Each chunk's text work happens once and is shared by the
            // three collectors, which previously normalized the body
            // twice, lowercased it once per numeric pattern, and
            // recomputed the example snippet for every new candidate.
            // Token order is unchanged: normalizing "title body"
            // yields the title tokens followed by the body tokens,
            // because the joining space is a separator.
            let normalizedTitle = SearchTextNormalizer.normalize(chunk.title)
            let normalizedBody = SearchTextNormalizer.normalize(chunk.body)
            let snippet = chunk.shortBody
            collectTokens(
                from: chunk,
                normalizedTitle: normalizedTitle,
                normalizedBody: normalizedBody,
                snippet: snippet,
                into: &accumulator
            )
            collectNumericExpressions(
                from: chunk,
                lowercasedBody: chunk.body.lowercased(),
                snippet: snippet,
                using: numericExpressions,
                into: &accumulator
            )
            collectPhraseCandidates(
                from: chunk,
                normalizedBody: normalizedBody,
                snippet: snippet,
                into: &accumulator
            )
        }

        try Task.checkCancellation()

        return accumulator.values
            .filter { $0.frequency >= 1 }
            .sorted {
                if $0.frequency == $1.frequency {
                    return $0.expression < $1.expression
                }

                return $0.frequency > $1.frequency
            }
            .prefix(limit)
            .map {
                ExpressionCandidatePayload(
                    documentID: $0.documentID,
                    documentTitle: $0.documentTitle,
                    expression: $0.expression,
                    normalizedExpression: $0.normalizedExpression,
                    kind: $0.kind,
                    frequency: $0.frequency,
                    examplePageNumber: $0.examplePageNumber,
                    exampleSnippet: $0.exampleSnippet
                )
            }
    }

    static func suggestedAliases(for expression: String) -> [String] {
        let normalized = SearchTextNormalizer.normalize(expression)

        if normalized.contains("타이어") || normalized.contains("휠") {
            return ["바퀴", "타이어", "휠"]
        }

        if normalized.contains("배터리") || normalized.contains("방전") {
            return ["방전됐어", "배터리 문제", "전원이 안 켜져"]
        }

        if normalized.contains("보증") {
            return ["보증 기간", "무상 수리", "AS 가능 기간"]
        }

        if normalized.contains("필터") {
            return ["필터 교체", "청소 주기", "소모품"]
        }

        if normalized.contains("충전") {
            return ["충전 시간", "급속 충전", "완속 충전"]
        }

        return []
    }

    private static func collectTokens(
        from chunk: DocumentChunk,
        normalizedTitle: String,
        normalizedBody: String,
        snippet: String,
        into accumulator: inout [String: CandidateAccumulator]
    ) {
        for rawToken in normalizedTitle.split(separator: " ")
            + normalizedBody.split(separator: " ") {
            let token = String(rawToken)
            guard isUsefulToken(token) else {
                continue
            }

            // Same test as the previous `[a-zA-Z]` search, without
            // compiling a regular expression for every token.
            let hasASCIILetter = token.unicodeScalars.contains {
                (65...90).contains($0.value) || (97...122).contains($0.value)
            }
            let kind: ExpressionCandidateKind = hasASCIILetter ? .english : .term
            add(
                expression: token,
                kind: kind,
                chunk: chunk,
                snippet: snippet,
                accumulator: &accumulator
            )
        }
    }

    private static let numericPatterns = [
        #"\d+(\.\d+)?\s?(mm|cm|m|kg|kw|kwh|v|a|psi|kpa|bar|인치|개월|년|일|시간|분)"#,
        #"\d+/\d+\s?R?\d+"#,
        #"\d{2,4}\s?(원|만원|km|page|p)"#
    ]

    private static func collectNumericExpressions(
        from chunk: DocumentChunk,
        lowercasedBody: String,
        snippet: String,
        using expressions: [NSRegularExpression],
        into accumulator: inout [String: CandidateAccumulator]
    ) {
        for expression in expressions {
            for match in matches(expression: expression, in: lowercasedBody) {
                add(
                    expression: match,
                    kind: .numeric,
                    chunk: chunk,
                    snippet: snippet,
                    accumulator: &accumulator
                )
            }
        }
    }

    private static func collectPhraseCandidates(
        from chunk: DocumentChunk,
        normalizedBody: String,
        snippet: String,
        into accumulator: inout [String: CandidateAccumulator]
    ) {
        let tokens = normalizedBody.split(separator: " ").map(String.init).filter { isUsefulToken($0) }
        guard tokens.count >= 2 else {
            return
        }

        for index in 0..<(tokens.count - 1) {
            let phrase = "\(tokens[index]) \(tokens[index + 1])"
            guard phrase.count <= 24 else {
                continue
            }

            add(
                expression: phrase,
                kind: .phrase,
                chunk: chunk,
                snippet: snippet,
                accumulator: &accumulator
            )
        }
    }

    private static func add(
        expression: String,
        kind: ExpressionCandidateKind,
        chunk: DocumentChunk,
        snippet: String,
        accumulator: inout [String: CandidateAccumulator]
    ) {
        let normalized = SearchTextNormalizer.normalize(expression)
        guard normalized.isEmpty == false else {
            return
        }

        if var existing = accumulator[normalized] {
            existing.frequency += 1
            accumulator[normalized] = existing
        } else if accumulator.count < maxCandidateCount {
            accumulator[normalized] = CandidateAccumulator(
                documentID: chunk.documentID,
                documentTitle: chunk.documentTitle,
                expression: expression,
                normalizedExpression: normalized,
                kind: kind,
                frequency: 1,
                examplePageNumber: chunk.pageNumber,
                exampleSnippet: snippet
            )
        }
    }

    nonisolated private static func isUsefulToken(_ token: String) -> Bool {
        guard token.count >= 2 else {
            return false
        }

        guard token.count <= 24 else {
            return false
        }

        guard stopwords.contains(token) == false else {
            return false
        }

        if token.allSatisfy(\.isNumber) {
            return false
        }

        return true
    }

    private static func matches(expression: NSRegularExpression, in text: String) -> [String] {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        let nsText = text as NSString
        return expression.matches(in: text, range: range).compactMap { match in
            // Token and phrase candidates are capped at 24 characters,
            // but the numeric patterns' digit runs are not: a long
            // number before a unit became a candidate of that length,
            // stored whole and carried into rewrite and display.
            // Decide from the match range before materializing it, so
            // an overlong match is dropped without copying it. The
            // patterns match only digits, a dot or slash, one space,
            // and a unit, all in the BMP, so the UTF-16 length is the
            // character count the other caps measure.
            guard match.range.length <= 24 else {
                return nil
            }
            // A match carved from a longer number is a different
            // value: the bounded pattern read `3456원` out of
            // `123456원`, and the decimal pattern read `5 mm` out of
            // `.5 mm`. A digit or dot immediately before the match
            // means the number continues there, so drop it whole
            // instead of admitting the tail.
            if match.range.location > 0 {
                let previous = nsText.character(at: match.range.location - 1)
                if previous == 46
                    || (previous >= 48 && previous <= 57)
                    || (previous >= 0xFF10 && previous <= 0xFF19) {
                    return nil
                }
            }
            guard let matchRange = Range(match.range, in: text) else {
                return nil
            }

            return String(text[matchRange])
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }
}

nonisolated private struct CandidateAccumulator {
    let documentID: UUID?
    let documentTitle: String
    let expression: String
    let normalizedExpression: String
    let kind: ExpressionCandidateKind
    var frequency: Int
    let examplePageNumber: Int
    let exampleSnippet: String
}

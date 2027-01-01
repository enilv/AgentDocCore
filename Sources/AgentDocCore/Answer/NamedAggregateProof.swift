import Foundation

/// Proof for explicit Korean named aggregates. Metric, owner, and quantity
/// must be bound by one original sentence; topical mentions never suffice.
struct NamedAggregateProof {
    private enum Kind {
        case reportedExpense(year: String, owner: String, metric: String)
        case rankedCount(owner: String, metric: String, unit: String, least: Bool)
        case statedScalar([String])
        case statedProcedure([String])
    }

    private let kind: Kind
    private static let label = #"[가-힣A-Za-z][가-힣A-Za-z0-9 ·-]{1,56}?"#
    private static let integer = #"(?:[0-9]{1,3}(?:,[0-9]{3})+|[0-9]{1,12})"#

    init?(_ query: String) {
        let query = Self.flatten(query)
        if let patterns = Self.returnProcedure(query) {
            kind = .statedProcedure(patterns)
            return
        }
        if let patterns = Self.typedScalars(query) ?? Self.memberSubset(query) {
            kind = .statedScalar(patterns)
            return
        }
        if let parts = Self.groups(#"^(?:이 (?:문서|보고서|발표)에서 )?([12]\d{3})년 ("# + Self.label
                + #")의 실제 총 ("# + Self.label + #"(?:비|비용|경비|지출액))(?:은|는) (?:정확히 )?몇\s*원(?:인가요|입니까|이었나요|인가)\s*\?$"#, query),
           parts.count == 3 {
            kind = .reportedExpense(year: parts[0], owner: parts[1], metric: parts[2])
            return
        }
        guard let parts = Self.groups(#"^(?:이 (?:문서|보고서|발표)에서 )?("# + Self.label
            + #") 수가 가장 (적|많)었던 ("# + Self.label + #")의 ("# + Self.label
            + #")(?:은|는) 몇\s*(개\s*(?:관|소|곳|교|점)?|곳|명|대|건)(?:이었나요|였나요|인가요|입니까|인가)\s*\?$"#, query),
            parts.count == 5, parts[0] == parts[3] else { return nil }
        kind = .rankedCount(owner: parts[2], metric: parts[0], unit: Self.compact(parts[4]), least: parts[1] == "적")
    }

    func answer(from results: [DocumentSearchResult], originals: [DocumentChunk]) -> GroundedAnswer {
        let ids = Set(results.map(\.chunk.id))
        let source = Dictionary(grouping: originals.filter { ids.contains($0.id) }, by: \.id)
        var matched: [(result: DocumentSearchResult, value: String)] = []
        var seen = Set<UUID>()
        for result in results where seen.insert(result.chunk.id).inserted {
            let chunk = result.chunk
            guard let copies = source[chunk.id], copies.count == 1, let original = copies.first,
                  original.documentID == chunk.documentID, original.pageNumber == chunk.pageNumber,
                  original.ordinal == chunk.ordinal, original.sourceLineRange == chunk.sourceLineRange,
                  original.citation == result.citation, Data(original.body.utf8) == Data(chunk.body.utf8),
                  chunk.pageNumber > 0 || chunk.sourceLineRange != nil, chunk.body.utf8.count <= 16_384 else { continue }
            let sentences = Self.flatten(chunk.body).components(separatedBy: ". ")
            for sentence in sentences {
                if let value = proof(sentence) { matched.append((result, value)) }
            }
        }
        let procedure: Bool
        if case .statedProcedure = kind { procedure = true } else { procedure = false }
        guard Set(matched.map { Self.compact($0.value) }).count == 1,
              Set(matched.map { $0.result.chunk.documentID }).count == 1, let hit = matched.first else {
            return GroundedAnswer(state: .insufficientEvidence, title: procedure ? "요청한 처리 방식을 확인하지 못했어요" : "요청한 항목의 수치를 확인하지 못했어요",
                summary: procedure ? "원문에서 같은 대상과 조건에 해당하는 처리 방식을 확인할 수 없어요." : "원문에서 같은 대상과 항목에 해당하는 수치·단위를 확인할 수 없어요.",
                highlights: [], snippets: [], confidenceLabel: "근거 부족", sourceCount: 0,
                footerNote: procedure ? "다른 처리 방식으로 대신하지 않아요." : "다른 대상의 수치나 다른 항목의 단위로 대신하지 않아요.")
        }
        return GroundedAnswer(state: .grounded, title: procedure ? "원문 처리 방식" : "원문 수치", summary: hit.value,
            highlights: [], snippets: [EvidenceSnippet(title: hit.result.chunk.title, body: hit.result.chunk.body,
                citation: hit.result.citation, sourceChunkID: hit.result.chunk.id)], confidenceLabel: "원문 확인",
            sourceCount: 1, footerNote: procedure ? "원문에서 요청한 대상과 조건이 연결된 처리 방식입니다." : "원문에서 요청한 대상과 항목이 연결된 수치입니다.")
    }

    private func proof(_ sentence: String) -> String? {
        switch kind {
        case let .statedScalar(patterns), let .statedProcedure(patterns):
            return patterns.lazy.compactMap { Self.groups($0, sentence)?.first }.first
        case let .reportedExpense(year, owner, metric):
            let number = Self.integer
            let won = "(?:" + number + "조\\s*)?(?:" + number + "억\\s*)?(?:" + number + "만\\s*)?(?:" + number + "\\s*)?원"
            let pattern = "^" + year + "년 " + Self.literal(owner) + "의 실제 총 " + Self.literal(metric)
                + "(?:은|는) (" + won + ")(?:입니다|이었다|이었습니다|으로 집계되었습니다|으로 집계됐습니다)\\.?$"
            return Self.groups(pattern, sentence)?.first.flatMap { value in
                value.contains(where: \.isNumber) ? value : nil
            }
        case let .rankedCount(owner, metric, unit, least):
            let compactUnit = unit.map { Self.literal(String($0)) }.joined(separator: #"\s*"#)
            // PDF line wrapping can introduce a space within a named entity.
            // Permit that spacing only between the exact requested characters.
            let ownerPattern = Self.compact(owner).map { Self.literal(String($0)) }.joined(separator: #"\s*"#)
            let heading = #"^(?:지역별 |기관별 |유형별 |항목별 )?"# + Self.literal(metric) + " 수(?:는|가) "
            let pair = Self.groups(heading + "(" + Self.label + #")(?:이|가)\s+("#
                + Self.integer + #")\s*"# + compactUnit + #"(?:으로|로) 가장 "#
                + (least ? "많고" : "적고") + #",\s*"# + ownerPattern + #"(?:이|가)\s+(("#
                + Self.integer + #")\s*"# + compactUnit + #")(?:으로|로) 가장 "#
                + (least ? "적었습니다" : "많았습니다") + #"\.?$"#, sentence)
            guard let pair, pair.count == 4, Self.compact(pair[0]) != Self.compact(owner),
                  let other = Self.count(pair[1]), let selected = Self.count(pair[3]),
                  least ? selected < other : selected > other else { return nil }
            return pair[2]
        }
    }

    // An unqualified committee on another page is not proof of the requested group.
    private static func memberSubset(_ query: String) -> [String]? {
        guard let parts = groups(#"^("# + label + #"(?:위원회|협의회))(?:에서|의) ("#
            + label + #"(?:위원|위원장)|위원장)(?:은|는) (?:정확히 )?몇\s*(?:명|인)(?:인가요|입니까|인가)\s*\?(?:\s*전체 위원 수가 아니라 \2만 알려주세요\.)?$"#, query),
            parts.count == 2 else { return nil }
        let group = literal(parts[0]), role = literal(parts[1])
        let number = "(" + integer + #"\s*(?:명|인))"#
        return [
            "^" + group + "(?:에서|의) " + role + "(?:은|는) " + number + #"(?:입니다|이다|으로 구성됩니다|으로 구성한다)\.?$"#,
            "^" + group + "(?:는|은) " + role + " " + number + #"(?:으로|로) 구성(?:합니다|한다|됩니다|된다)\.?$"#
        ]
    }

    private static func returnProcedure(_ query: String) -> [String]? {
        guard let fields = groups(#"^(?:빌린|대출한)\s+("# + label + #")의 대출\s*기간이 (?:끝나면|만료되면|지나면) (?:회원|이용자|대출자)(?:이|가) 직접 반납해야 하나요\?(?:\s*규정의 반납 방식을 알려주세요\.)?$"#, query),
              let object = fields.first else { return nil }
        // PDF extraction can omit inter-word whitespace; the literal subject is still required.
        let noun = compact(object).map { literal(String($0)) }.joined(separator: #"\s*"#)
        let article = #"(?:제\s*[0-9]+\s*조\s*\("# + noun + #"\s*의\s*반납\s*\)\s*)?"#
        let head = "^" + article + #"(?:대출\s*한\s*)?"# + noun + #"(?:의\s*반납(?:은|는)|(?:은|는))\s*대출\s*기간이\s*(?:지나면|끝나면|만료되면)\s*"#
        return [head + #"(자동\s*으로\s*반납\s*(?:처리\s*)?(?:된다|됩니다))\.?$"#,
                head + #"((?:회원|이용자|대출자)(?:이|가)\s*직접\s*반납\s*해야\s*(?:한다|합니다))\.?$"#]
    }

    /// Explicit fee, headcount and cap questions require the requested
    /// numeric type and all of the named field's original qualifiers.
    private static func typedScalars(_ query: String) -> [String]? {
        let won = "(" + integer + #"(?:\.[0-9]+)?\s*(?:억|만|천)?\s*원)"#
        let amountEnd = #"(?:입니다|이다|이었습니다|으로\s*정해졌습니다)\.?$"#
        let quantityQuestion = #"(?:인가요|입니까|이었나요|인가|이었습니까)\s*\?$"#
        if let parts = groups(#"^("# + label + #")(?:을|를) (잃어버려|분실하여|훼손되어) (재발급|재발행)할 경우 (?:정해진 )?\3 (수수료|비용|요금)(?:은|는) (?:정확히 )?몇\s*원"# + quantityQuestion, query),
           parts.count == 4 {
            let loss = parts[1] == "훼손되어" ? "훼손" : "분실"
            let owner = literal(parts[0]), action = literal(parts[2]), fee = literal(parts[3])
            let when = loss + #"(?:한 경우|했을 경우|\s*시)"#
            let field = action + #"\s*"# + fee + #"(?:은|는)\s*"#
            return ["^" + owner + "(?:을|를) " + when + " " + field + won + amountEnd,
                    "^" + owner + #"(?:의)?\s+"# + when + " " + field + won + amountEnd]
        }
        if let parts = groups(#"^(?:[^.!?]{4,46}? (?:말고|아니라) )?실제 ([12]\d{3})년에? ("#
            + label + #")(?:이|가) (위촉|채용|임명|등록|선발)한 ("# + label
            + #") 총(?:\s*인원|\s*인원수|\s*인원 수)(?:은|는) (?:정확히 )?몇\s*명"# + quantityQuestion, query), parts.count == 4 {
            let year = parts[0] + "년(?:에)? ", owner = literal(parts[1]), action = literal(parts[2]), role = literal(parts[3])
            let count = "(" + integer + #"\s*명)"#
            let head = owner + "(?:이|가) " + role + #"\s+"#
            return ["^(?:실제 )?" + year + owner + "(?:이|가) (?:실제 )?" + action + "한 " + role
                + #" 총\s*인원(?:\s*수)?(?:은|는)\s*"# + count
                + #"(?:입니다|이었다|이었습니다|으로 집계되었습니다)\.?$"#,
                "^" + year + head + count + "(?:을|를) (?:실제로 )?" + action
                + #"(?:했습니다|하였습니다|했다)\.?$"#]
        }
        if let parts = groups(#"^(?:[^.!?]{2,36}? 말고 )?("# + label + #")의 ("# + label
            + #"(?:비|비용|요금|수수료))(?:에 적용되는|의) (?:고정 )?(?:상한액|최대 한도)(?:은|는) (?:정확히 )?몇\s*원"# + quantityQuestion, query),
           parts.count == 2 {
            let field = literal(parts[0]) + "의 " + literal(parts[1])
            return ["^" + field + #"(?:의|에 적용되는) (?:고정 )?(?:상한액|최대 한도)(?:은|는)\s*"# + won + amountEnd,
                    "^" + field + #"(?:은|는)\s*"# + won + #"(?:을|를) 초과할 수 없습니다\.?$"#]
        }
        return nil
    }

    private static func flatten(_ value: String) -> String {
        value.precomposedStringWithCanonicalMapping.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
    private static func compact(_ value: String) -> String { value.filter { !$0.isWhitespace } }
    private static func count(_ value: String) -> Int? { Int(value.replacingOccurrences(of: ",", with: "")) }
    private static func literal(_ value: String) -> String { NSRegularExpression.escapedPattern(for: value) }
    private static func groups(_ pattern: String, _ value: String) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) else { return nil }
        return (1..<match.numberOfRanges).map { index in
            Range(match.range(at: index), in: value).map { String(value[$0]) } ?? ""
        }
    }
}

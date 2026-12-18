import Foundation

public enum GroundedAnswerState: String, Sendable {
    case sample = "샘플"
    case grounded = "근거 확인"
    case insufficientEvidence = "근거 부족"
    case noDocuments = "문서 없음"

    public var iconSystemName: String {
        switch self {
        case .sample:
            "sparkles"
        case .grounded:
            "checkmark.seal.fill"
        case .insufficientEvidence:
            "exclamationmark.triangle.fill"
        case .noDocuments:
            "doc.badge.plus"
        }
    }
}

/// Only explicit Korean scalar width questions. Ownership is literal; a
/// vehicle accessory is not the vehicle and a power value is not a length.
private struct ExplicitWidthRequest {
    private let owner: String

    init?(query: String) {
        guard let parts = Self.captures(#"^\s*(.+?)의\s*(?:전폭|너비|폭)(?:은|는)\s*(?:얼마인가요|몇\s*[가-힣]+인가요)[?？]?\s*$"#, query) else { return nil }
        owner = Self.compact(parts[0])
    }

    static func isWidthLabel(_ label: String) -> Bool {
        ["전폭", "너비", "폭"].contains(compact(label))
    }

    func matchesOwner(_ candidate: String) -> Bool {
        Self.compact(candidate) == owner
    }

    static func hasLengthValue(_ value: String, tableLabel: String? = nil) -> Bool {
        if value.range(of: #"^\s*(?:약\s*)?\d+(?:[.,]\d+)*\s*(?:mm|cm|m)(?=$|\s|[.,;!?)]|입니다|이다|이며|이고)"#,
                       options: [.regularExpression, .caseInsensitive]) != nil { return true }
        // A numeric cell may use the explicit unit in its own width column,
        // never a neighboring column, heading or unrelated sentence's unit.
        guard let tableLabel,
              tableLabel.range(of: #"^\s*(?:전폭|너비|폭)\s*\(\s*(?:mm|cm|m)\s*\)\s*$"#,
                               options: [.regularExpression, .caseInsensitive]) != nil else { return false }
        return value.range(of: #"^\s*\d+(?:[.,]\d+)*\s*$"#, options: .regularExpression) != nil
    }

    func supports(_ text: String) -> Bool {
        text.components(separatedBy: .newlines).contains { line in
            guard let parts = Self.captures(#"^\s*(.+?)의\s*(전폭|너비|폭)(?:은|는)\s*(.*)$"#, line) else { return false }
            return matchesOwner(parts[0]) && Self.hasLengthValue(parts[2])
        }
    }

    private static func compact(_ text: String) -> String { text.lowercased().filter { !$0.isWhitespace } }
    private static func captures(_ pattern: String, _ text: String) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text)) else { return nil }
        return (1..<match.numberOfRanges).compactMap {
            Range(match.range(at: $0), in: text).map { String(text[$0]) }
        }
    }
}

/// A conservative, local admission check. Retrieval scores alone are not evidence
/// that a paragraph contains the requested attribute or the requested model.
private struct EvidenceRequest {
    private struct Facet {
        let queries: [String]
        let labels: [String]
        let value: String
        var unit: String? = nil

        func isSupported(in text: String) -> Bool {
            let clauses = text.replacingOccurrences(
                of: #"(?<=[.!?;])\s+|,\s+(?!\d)|이며\s*|이고\s*|반면\s*|\band\b"#,
                with: "\u{001F}", options: [.regularExpression, .caseInsensitive]
            ).components(separatedBy: "\u{001F}")
            return clauses.contains { EvidenceRequest.contains(labels, in: $0) && EvidenceRequest.has(value, in: $0) }
        }
    }

    let query: String
    let terms: [String]
    private let facets: [Facet]
    private let models: [String]
    private let topics: [[String]]
    private let subjects: [[String]]
    private let widthRequest: ExplicitWidthRequest?
    private let filterCoverModel: String?
    private let methodPattern: String?
    private let methodSubject: String?
    private let conditionalStem: String?

    init(query originalQuery: String, rewrite: QueryRewritePreview) {
        let query = rewrite.originalQuery == originalQuery ? rewrite.requestQuery : originalQuery
        // Lowercase once: `contains` used to re-lowercase the whole
        // query for every facet, topic, and subject group below, and
        // the stored query is already the lowercased form.
        let normalizedQuery = query.lowercased()
        self.query = normalizedQuery
        widthRequest = ExplicitWidthRequest(query: query)
        terms = rewrite.primaryTerms
        let attributeQuery = QuestionIntentRewriteService.removingFailedStartIdiom(normalizedQuery)
        var requested = Self.attributeFacets.filter { Self.contains($0.queries, inLowercased: attributeQuery) }.map { facet in
            if facet.queries.contains("기간"), Self.contains(["보증", "warranty"], inLowercased: normalizedQuery) {
                return Facet(queries: facet.queries, labels: ["보증", "warranty"], value: facet.value, unit: facet.unit)
            }
            return facet
        }
        // Refine a generic metric instead of treating its qualifier as a
        // second attribute. Otherwise two unrelated sentences could qualify.
        if let i = requested.firstIndex(where: { $0.queries.contains("기간") }),
           let action = ["연장", "취소", "변경", "신청"].first(where: { attributeQuery.contains($0) || rewrite.primaryTerms.contains($0) }) {
            let duration = requested[i]
            requested[i] = Facet(queries: duration.queries, labels: [action], value: duration.value, unit: duration.unit)
        }
        let fees = EvidenceVocabulary.feeNames.filter { Self.contains($0, inLowercased: attributeQuery) }
        if !fees.isEmpty {
            requested.removeAll { $0.queries.contains("요금") }
            requested += fees.map { Facet(queries: $0, labels: $0, value: Self.money + "|무료|면제") }
        }
        // A fee refund or another item's deposit is not evidence about this deposit.
        if Self.contains(["deposit"], inLowercased: attributeQuery),
           Self.contains(Self.refundTerms, inLowercased: attributeQuery) || Self.has(#"\bdeposit\b.{0,16}\bback\b"#, in: attributeQuery) {
            let qualifier = Self.matches(#"\b[a-z]+(?=\s+deposit\b)"#, in: attributeQuery).first
            let owner = qualifier.flatMap { ["a", "the", "my", "our", "this", "that", "your", "is"].contains($0) ? nil : $0 }
            let label = owner.map { $0 + " deposit" } ?? "deposit"
            requested.removeAll { $0.queries == Self.refundTerms }
            requested.append(Facet(queries: Self.refundTerms, labels: [label], value: #"refund|deposit\s+back"#))
        }
        facets = requested
        models = Self.modelIdentifiers(in: query)
        filterCoverModel = models.count == 1
            && Self.has(#"^[a-z]{1,12}[-_]?\d{1,6}[a-z]?\s+필터(?:의)?\s+외부\s+덮개\s*[?？]?$"#, in: query)
            ? models.first : nil
        let actions = Self.matches(#"[가-힣]{2,5}려면"#, in: normalizedQuery)
        conditionalStem = facets.isEmpty && normalizedQuery.contains("조건")
            && Self.contains(["어떻게", "방법"], inLowercased: normalizedQuery) && actions.count == 1
            ? String(actions[0].dropLast(2)) : nil

        // Distinguish the requested predicate from a completed action
        // used as a modifier ("헹군 뒤 ... 말립니다").
        let rinse = Self.has(#"헹구|헹궈|헹굼|헹굴"#, in: normalizedQuery)
        let dry = Self.has(#"말리|말려|말릴|건조"#, in: normalizedQuery)
        if conditionalStem == nil, facets.isEmpty, rinse != dry,
           Self.has(#"어떻게|방법|어떤\s*물"#, in: normalizedQuery) {
            methodPattern = rinse ? #"헹구|헹궈|헹굽|헹군다|헹굼"# : #"말리|말려|말립|말린다|건조"#
            let noun = Self.matches(#"(?<![가-힣])[가-힣]{2,}(?:은|는|을|를)(?=\s)"#, in: normalizedQuery).first
            methodSubject = noun.map { String($0.dropLast()) }
        } else {
            methodPattern = nil
            methodSubject = nil
        }
        let topicGroups = [
            ["타이어", "바퀴", "휠", "tire", "tyre", "wheel"],
            ["충전", "급속", "완속", "charging", "charge"],
            ["방전", "시동", "점프", "discharge"],
            ["배터리", "battery"], ["필터", "filter"], ["보증", "무상", "warranty"],
            ["와이퍼", "wiper"], ["견인", "towing"], ["관리비"], ["반품"],
            ["예약"], ["계약"], ["누수"], ["노트북", "laptop"], ["날씨", "weather"],
            ["냉장고"], ["보험"], ["공기청정기", "air purifier"]
        ]
        topics = topicGroups.filter { Self.contains($0, inLowercased: normalizedQuery) }
        let subjectGroups = [
            ["프리필터", "프리 필터", "prefilter", "pre-filter"],
            ["집진 필터", "집진필터", "hepa filter", "dust filter"]
        ]
        subjects = subjectGroups.filter { Self.contains($0, inLowercased: normalizedQuery) }
    }

    func accepts(_ chunk: DocumentChunk) -> Bool {
        if let widthRequest, !widthRequest.supports(chunk.body) { return false }
        // An undated local paragraph cannot establish a live forecast or quote.
        if Self.contains(["날씨", "weather", "주가", "환율", "stock price", "exchange rate"], inLowercased: query),
           Self.contains(["내일", "오늘", "지금", "현재", "실시간", "tomorrow", "today", "current", "live"], inLowercased: query),
           !Self.contains(["주의", "방법", "조치", "절차", "precaution", "procedure"], inLowercased: query) { return false }
        // One lowercased context for every topic group, instead of
        // re-lowercasing the whole chunk body per group.
        if !topics.isEmpty {
            let normalizedContext = (chunk.documentTitle + "\n" + chunk.title + "\n" + chunk.body).lowercased()
            guard topics.allSatisfy({ Self.contains($0, inLowercased: normalizedContext) }) else { return false }
        }
        guard modelMatches(chunk.body, title: chunk.documentTitle, strict: false) else { return false }
        return facets.allSatisfy { $0.isSupported(in: chunk.body) }
    }

    func acceptsStatement(_ text: String, chunk: DocumentChunk) -> Bool {
        if let widthRequest, !widthRequest.supports(text) { return false }
        if let methodPattern {
            guard Self.has(methodPattern, in: text) else { return false }
            if let methodSubject {
                let target = NSRegularExpression.escapedPattern(for: methodSubject)
                guard Self.has(#"(?<![가-힣])"# + target + #"(?:은|는|을|를)\s"#, in: text) else { return false }
            }
        }
        if let filterCoverModel {
            let model = NSRegularExpression.escapedPattern(for: filterCoverModel)
            guard Self.has(#"^\s*"# + model + #"\s+필터의\s+외부\s+덮개(?:를|는|가)\s+"#, in: text) else { return false }
        }
        guard modelMatches(text, title: chunk.documentTitle + " " + chunk.title) else { return false }
        // The subject groups and the password check below share one
        // lowercased copy of the statement, computed only when one
        // of them will actually read it.
        let asksPassword = Self.contains(["비밀번호", "password", "패스워드"], inLowercased: query)
            && !Self.contains(["기본", "초기", "default", "initial"], inLowercased: query)
        let normalizedText = (!subjects.isEmpty || asksPassword) ? text.lowercased() : nil
        if let normalizedText {
            guard subjects.allSatisfy({ Self.contains($0, inLowercased: normalizedText) }) else { return false }
        }
        // A nearby heading or a value in a different clause cannot establish
        // the requested attribute/value relationship.
        guard facets.allSatisfy({ $0.isSupported(in: text) }) else { return false }
        if asksPassword, let normalizedText,
           Self.contains(["기본", "초기", "default", "initial"], inLowercased: normalizedText) { return false }
        // A prohibition above a threshold does not establish permission below it.
        if Self.contains(["해도", "돼", "괜찮", "allowed", "safe"], inLowercased: query) {
            for comparison in ["초과", "미만", "이상", "이하"] where query.contains(comparison) {
                guard text.contains(comparison) else { return false }
            }
            let conditions = Self.matches(#"[+\-−]?\d+(?:\.\d+)?\s*(?:[a-z/%]+)?\s*(?:초과|미만|이상|이하)"#, in: query)
            let source = text.lowercased().filter { !$0.isWhitespace }
            for condition in conditions {
                let literal = NSRegularExpression.escapedPattern(for: condition.filter { !$0.isWhitespace })
                guard Self.has(#"(?<![0-9.,+\-−])"# + literal, in: source) else { return false }
            }
        }
        return true
    }

    /// A bounded selection correction, not a general Korean relation verifier.
    /// Only explicit filter method questions and simple finite rinse/dry clauses
    /// participate. Unsupported queries/clauses preserve the legacy candidate set.
    func methodAlignedStatements(in statements: [String]) -> [String] {
        let methodQuery = #"어떻게|방법|어떤\s*물"#
        let queryUnsupported = #"시간|기간|주기|횟수|얼마|몇|주의|금지|않|하지|말아|가능|경우|때|다면|라면|으면|구면|리면|하면|전후|전에|후에|순서|도\s*되"#
        let queryRinse = #"헹구|헹궈|헹굼|헹굴"#
        let queryDry = #"말리|말려|말릴|건조"#
        guard facets.isEmpty, topics.count == 1, Self.contains(["필터"], inLowercased: query),
              Self.has(methodQuery, in: query), !Self.has(queryUnsupported, in: query),
              !Self.contains(["해도", "돼", "괜찮", "allowed", "safe"], inLowercased: query),
              Self.has(queryRinse, in: query) != Self.has(queryDry, in: query) else { return statements }
        let rinse = Self.has(queryRinse, in: query)
        let actionMention = rinse ? #"헹"# : #"말리|말려|말린|건조"#
        let clauseUnsupported = #"[\"“”‘’'<>]|라고|다고|다면|라면|으면|구면|리면|경우|일\s*때|때는|지\s*(?:않|말)|하면|하기\s*(?:전|후)|(?:고|며)\s|금지|금합니다|금한다"#
        // Do not remove a condition/prohibition or a reported/coordinated clause
        // in favor of an affirmative sentence of the same action.
        guard !statements.contains(where: {
            Self.has(actionMention, in: $0) && (Self.has(clauseUnsupported, in: $0) || Self.isForbidden($0))
        }) else { return statements }

        let target: String
        if Self.contains(["프리필터", "프리 필터"], inLowercased: query) {
            target = #"프리\s*필터"#
        } else if Self.contains(["집진필터", "집진 필터"], inLowercased: query) {
            target = #"집진\s*필터"#
        } else {
            // A generic target must not be silently resolved to one subtype.
            guard subjects.isEmpty else { return statements }
            target = "필터"
        }
        let rinsePredicate = #"(?:헹군다|헹굽니다|헹구세요|헹구십시오)"#
        let dryPredicate = #"(?:말린다|말립니다|말리세요|말리십시오|건조한다|건조합니다|건조하세요|건조하십시오)"#
        let modifier = #"(?:(?:분리한|분리된|헹군|말린|젖은|세척한)\s+)?"#
        let predicate = rinse ? rinsePredicate : dryPredicate
        let targetPrefix = "^" + modifier + target + #"(?:은|는|을|를)\s+"#
        let pattern = targetPrefix + #"[^.!?;\n]*"#
            + predicate + #"[.!?]?$"#
        let aligned = statements.filter { statement in
            // Ignore headings only for analysis; return the untouched source
            // statement, including any heading, punctuation and whitespace.
            let contentLines = statement.components(separatedBy: .newlines).map {
                $0.trimmingCharacters(in: .whitespaces)
            }.filter { !$0.isEmpty && !Self.has(#"^(?:\[[^\]]+\]|#{1,6}\s+.+)$"#, in: $0) }
            guard contentLines.count == 1, let clause = contentLines.first,
                  topics.allSatisfy({ Self.contains($0, in: clause) }),
                  subjects.allSatisfy({ Self.contains($0, in: clause) }),
                  let prefix = clause.range(of: targetPrefix, options: [.regularExpression, .caseInsensitive]) else { return false }
            // A target mentioned in a container/topic phrase does not bind a
            // different explicit object to the requested action.
            let remainder = String(clause[prefix.upperBound...])
            guard !Self.has(#"[가-힣]+(?:을|를)(?:\s|$)"#, in: remainder) else { return false }
            return Self.has(pattern, in: clause)
        }
        // No new insufficient/grounded outcome is invented outside this grammar.
        return aligned.isEmpty ? statements : aligned
    }

    /// Select only a single complete, explicitly conditional action sentence.
    /// Other query grammar keeps the existing selection. Within this bounded
    /// conditional query, unsupported or ambiguous source clauses must abstain.
    func conditionalActionStatements(in statements: [String]) -> [String] {
        guard let stem = conditionalStem else { return statements }
        let literal = NSRegularExpression.escapedPattern(for: stem)
        let subjectPattern = #"(?<![가-힣])[가-힣]{2,}(?:은|는)(?=\s)"#
        let isConditionalAction: (String) -> Bool = { text in
            Self.has(#"경우에만"#, in: text) && Self.has(#"때(?:는|에)"#, in: text)
                && Self.has(literal + #"며"#, in: text)
                && Self.has(literal + #"지\s*않(?:는다|습니다|아요)"#, in: text)
        }
        let candidates = statements.filter { text in
            let subjects = Self.matches(subjectPattern, in: text).map { String($0.dropLast()) }
            let hasRequestedSubject = subjects.contains { query.contains($0) }
            let hasOtherSubject = subjects.contains { !query.contains($0) }
            return !(isConditionalAction(text) && hasRequestedSubject && hasOtherSubject)
        }
        let matches = candidates.filter { text in
            let subjects = Self.matches(subjectPattern, in: text)
            let subjectMatches = subjects.contains { query.contains(String($0.dropLast())) }
            return subjectMatches && isConditionalAction(text)
        }
        // Never let legacy scoring choose a rejected/ambiguous condition or a
        // generic instruction from another chunk as its verified replacement.
        return matches.count == 1 ? matches : []
    }

    var requiresUniqueCondition: Bool { conditionalStem != nil }

    /// A simple warranty question that names no document or product.
    var asksUnscopedWarrantyPeriod: Bool {
        Self.has(#"^보증\s*기간(?:은|이)?\s*(?:얼마|몇\s*(?:년|개월))인가요[?？]?$"#, in: query)
    }

    /// Compare only complete, unconditional warranty sentences, not
    /// unrelated durations from another clause. Treat 2 years and 24 months
    /// as the same term. Unsupported wording stays on the existing path.
    func warrantyMonths(in statement: String) -> Int? {
        let pattern = #"^(?:이\s+제품의\s+)?보증\s*기간(?:은|이)\s+(?:구매일(?:로부터|\s*기준)\s+)?[0-9]{1,4}\s*(?:년|개월)(?:입니다|이다)[.]?$"#
        guard Self.has(pattern, in: statement),
              let end = statement.range(of: #"[0-9]{1,4}\s*(?:년|개월)"#, options: .regularExpression) else { return nil }
        let term = statement[end]
        guard let count = Int(term.prefix(while: { $0.isASCII && $0.isNumber })) else { return nil }
        return term.hasSuffix("년") ? count * 12 : count
    }

    enum CancellationFeeScope {
        case unqualified, before, sameDay
    }

    enum CancellationFeeEvidence {
        case notApplicable
        case alternatives(String, String)
        case conflicting
    }

    var cancellationFeeScope: CancellationFeeScope? {
        let suffix = #"취소\s*수수료(?:는|가)?\s*얼마인가요[?？]?$"#
        if Self.has("^" + suffix, in: query) { return .unqualified }
        if Self.has(#"^(?:출발\s+)?당일\s+"# + suffix, in: query) { return .sameDay }
        if Self.has(#"^(?:출발\s+)?(?:하루\s*전|전날)\s+"# + suffix, in: query) { return .before }
        return nil
    }

    /// Preserve explicit fees from one source. Conflicts for the same
    /// boundary must not fall through to an arbitrary first statement.
    static func cancellationFeeEvidence(
        in statements: [String], scope: CancellationFeeScope
    ) -> CancellationFeeEvidence {
        var cases: [Bool: (amount: Int, statement: String)] = [:]
        var conflicts: Set<Bool> = []
        let pattern = #"(?<day>(?:출발\s+)?(?:하루\s*전|전날|당일))(?:에)?\s+취소(?:하면|\s*시),?\s*취소\s*수수료(?:는|가)\s*(?<fee>[0-9][0-9,]{0,11})\s*원(?:입니다|이다)[.]?$"#
        guard let regex = try? NSRegularExpression(pattern: "^" + pattern) else { return .notApplicable }
        for statement in statements {
            guard let match = regex.firstMatch(in: statement, range: NSRange(statement.startIndex..., in: statement)),
                  let day = Range(match.range(withName: "day"), in: statement),
                  let fee = Range(match.range(withName: "fee"), in: statement),
                  let amount = Int(statement[fee].filter { $0.isNumber }) else { continue }
            let sameDay = statement[day].contains("당일")
            if let previous = cases[sameDay], previous.amount != amount { conflicts.insert(sameDay) }
            else if cases[sameDay] == nil { cases[sameDay] = (amount, statement) }
        }
        switch scope {
        case .before: return conflicts.contains(false) ? .conflicting : .notApplicable
        case .sameDay: return conflicts.contains(true) ? .conflicting : .notApplicable
        case .unqualified:
            if !conflicts.isEmpty { return .conflicting }
            guard let before = cases[false], let dayOf = cases[true], before.amount != dayOf.amount else { return .notApplicable }
            return .alternatives(before.statement, dayOf.statement)
        }
    }

    var requestsMultipleAttributes: Bool { facets.count > 1 }

    func statementScore(_ text: String) -> Int {
        var score = 0
        if !topics.isEmpty {
            let normalizedText = text.lowercased()
            for topic in topics where Self.contains(topic, inLowercased: normalizedText) { score += 8 }
        }
        let explicitWarning = Self.contains(["금지", "주의", "해도", "안 되", "안되", "괜찮", "하면 안"], inLowercased: query)
        let procedure = Self.contains(["방법", "절차", "우선", "먼저", "어떻게", "뭘", "무엇"], inLowercased: query)
            || Self.has(#"다시\s*설정|초기화|재설정|\breset\b"#, in: query)
        if procedure && !explicitWarning && Self.isRequired(text) { score += 16 }
        if (explicitWarning || (!procedure && Self.contains(["해야", "하면"], inLowercased: query)))
            && Self.isForbidden(text) { score += 24 }
        if Self.contains(["방법", "어떻게", "어쩌", "조치", "시동", "방전"], inLowercased: query),
           Self.contains(["하십시오", "요청", "확인", "해야"], in: text) { score += 10 }
        return score
    }

    func preferredMetric(in text: String) -> String? {
        let units = facets.compactMap(\.unit)
        let values = Self.metrics(in: text)
        let hasMetric = units.isEmpty ? !values.isEmpty : values.contains { value in
            units.contains { Self.has("(?i)(?:" + $0 + ")$", in: value) }
        }
        // Keep subject, unit, range and condition together; never promote an
        // isolated number from a multi-value statement as the requested value.
        return hasMetric ? text : nil
    }

    private func modelMatches(_ text: String, title: String, strict: Bool = true) -> Bool {
        guard !models.isEmpty else { return true }
        let mentioned = Self.modelIdentifiers(in: text)
        if !mentioned.isEmpty {
            return models.allSatisfy(mentioned.contains) && (!strict || mentioned.allSatisfy(models.contains))
        }
        let titleModels = Self.modelIdentifiers(in: title)
        return models.allSatisfy(titleModels.contains)
    }

    static func isForbidden(_ text: String) -> Bool {
        if has(#"금지(?:되어|돼)?\s*있지\s*않|금지하지\s*않|금지(?:된|한)?\s*(?:것이\s*)?(?:아니|아닙|아닌)|not\s+(?:prohibited|forbidden)"#, in: text) { return false }
        return contains(["하지 마", "하지마", "마십시오", "마세요", "금지", "금합니다", "피하십시오", "해서는 안", "하면 안", "불가능", "do not", "must not", "never"], in: text)
    }

    static func isRequired(_ text: String) -> Bool {
        !isForbidden(text) && !has(#"않|아니|아닙|아닌|안\s*돼|안\s*되|not\b|never\b"#, in: text)
            && contains(["해야", "십시오", "세요", "must", "required"], in: text)
    }

    static func metrics(in text: String) -> [String] {
        matches(#"(?i)(?<![a-z0-9.,+\-−])[+\-−]?(?:\d{1,3}(?:,\d{3})+(?:\.\d+)?|\d+(?:[.,]\d+)?)\s*(?:kwh|wh|kw|km/h|kpa|psi|bar|mm|cm|km|kg|inch|months?|years?|hours?|minutes?|seconds?|개월|시간|인치|년|분|초|일|회|만원|원|w|v|a|%)(?![a-z0-9])"#, in: text)
    }

    private static func modelIdentifiers(in text: String) -> [String] {
        // A labeled password may itself look like a model identifier.
        // Ignore only the value here. The original statement still has
        // to pass the password and default-value checks.
        let entityText = text.replacingOccurrences(
            of: #"(?i)(?<![a-z0-9])(?:비밀번호|패스워드|password)\s*[:：]\s*[a-z0-9!@#$%*_-]+"#,
            with: " ", options: .regularExpression
        ).replacingOccurrences(
            of: #"(?i)(?:접수\s*번호|계약번호|증권번호|receipt number|policy number)\s*[:：]\s*[a-z0-9-]+"#,
            with: "", options: .regularExpression
        )
        return matches(#"(?i)(?<![a-z0-9])[a-z]{1,12}[-_]?\d{1,6}[a-z]?(?![a-z0-9])"#, in: entityText).map { $0.lowercased() }
    }

    private static func contains(_ terms: [String], in text: String) -> Bool {
        contains(terms, inLowercased: text.lowercased())
    }

    /// `contains` for text the caller already lowercased once and
    /// checks against several term groups; the verdict is the same
    /// as lowercasing inside every call.
    private static func contains(_ terms: [String], inLowercased normalized: String) -> Bool {
        terms.contains { term in
            if term.allSatisfy({ $0.isASCII }) {
                return has("(?<![a-z])" + NSRegularExpression.escapedPattern(for: term) + "(?![a-z])", in: normalized)
            }
            return normalized.contains(term)
        }
    }

    private static func has(_ pattern: String, in text: String) -> Bool {
        text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    private static func matches(_ pattern: String, in text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        return regex.matches(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text)).compactMap {
            guard let range = Range($0.range, in: text) else { return nil }
            return String(text[range])
        }
    }

    private static let refundTerms = ["refund", "refundable", "refunded", "refunds", "환불"]
    private static let money = #"\d[\d,.]*\s*(?:만원|원|usd|dollars?)|[$₩]\s*\d"#

    private static let attributeFacets: [Facet] = [
        Facet(queries: ["몇 권", "몇권"], labels: ["권"], value: #"\d+\s*권"#),
        Facet(queries: refundTerms, labels: refundTerms, value: #"refund|환불"#),
        Facet(queries: ["양도", "transfer"], labels: ["양도", "transfer"], value: #"양도|transfer"#),
        Facet(queries: ["접수번호", "접수 번호", "receipt number"], labels: ["접수번호", "접수 번호", "receipt number"], value: #"(?:접수\s*번호|receipt number)\s*[:：]\s*[a-z0-9][a-z0-9-]{3,}"#),
        Facet(queries: ["가격", "요금", "보험료", "금액", "보증금", "price", "cost", "fee"], labels: ["가격", "요금", "보험료", "금액", "보증금", "비용", "price", "cost", "fee"] + EvidenceVocabulary.feeNames.flatMap { $0 }, value: money),
        Facet(queries: ["전화", "연락처", "phone"], labels: ["전화", "연락처", "tel", "phone"], value: #"(?:\+?\d{1,3}[- )]+)?\d{2,4}[- )]+\d{3,4}[- ]+\d{4}"#),
        Facet(queries: ["계좌", "account number"], labels: ["계좌", "account"], value: #"(?:계좌(?:번호)?|account(?: number)?)\s*[:：]?\s*\d[\d -]{5,}"#),
        Facet(queries: ["계약번호", "증권번호", "policy number"], labels: ["계약번호", "증권번호", "policy"], value: #"(?:계약번호|증권번호|policy number)\s*[:：]\s*[a-z0-9][a-z0-9-]{3,}"#),
        Facet(queries: ["비밀번호", "패스워드", "password"], labels: ["비밀번호", "패스워드", "password"], value: #"(?:비밀번호|패스워드|password)\s*[:：]\s*[a-z0-9!@#$%*_-]{4,}"#),
        Facet(queries: ["주소", "address"], labels: ["주소", "address", "https://", "http://"], value: #"https?://[^\s]+|[가-힣]+(?:로|길)\s*\d|\d+\s+[a-z]+\s+(?:street|road|avenue)"#),
        Facet(queries: ["영업시간", "운영 시간", "opening hours"], labels: ["영업", "운영", "opening"], value: #"\d{1,2}\s*(?:시|:|am|pm)"#),
        Facet(queries: ["마지막", "정비 받은 날짜"], labels: ["마지막", "최근 정비", "정비일", "정비 받은"], value: #"\d{4}\s*(?:년|[./-])\s*\d{1,2}\s*(?:월|[./-])\s*\d{1,2}"#),
        Facet(queries: ["출력", "power", "와트"], labels: ["출력", "output", "power"], value: #"\d[\d.,]*\s*(?:kw|w)(?![a-z])"#, unit: "kw|w"),
        Facet(queries: ["전압", "볼트", "voltage"], labels: ["전압", "배터리", "전원", "voltage", "battery"], value: #"\d[\d.,]*\s*v(?![a-z])"#, unit: "v"),
        Facet(queries: ["무게", "weight"], labels: ["무게", "중량", "weight"], value: #"\d[\d.,]*\s*kg(?![a-z])"#, unit: "kg"),
        Facet(queries: ["용량", "capacity"], labels: ["용량", "capacity"], value: #"\d[\d.,]*\s*(?:kwh|wh|mah|ah|ℓ|ml|l)(?![a-z])"#, unit: "kwh|wh"),
        Facet(queries: ["공기압", "pressure", "바람"], labels: ["공기압", "압력", "pressure"], value: #"\d[\d.,]*\s*(?:psi|kpa|bar)(?![a-z])|\d{3}\s*\(\d{2}\)"#, unit: "psi|kpa|bar"),
        Facet(queries: ["기간", "기한", "언제까지", "주기", "시간", "몇 분", "몇 개월", "몇개월", "걸려", "며칠", "time", "period", "interval"], labels: ["기간", "기한", "마감", "연장", "만료일", "종료일", "주기", "시간", "보증", "교체", "충전", "소요", "수령", "이용일", "납부", "warranty", "period", "time", "interval"], value: #"\d[\d.,]*\s*(?:개월|년|일|분|시간|months?|years?|days?|hours?|minutes?)"#, unit: "개월|년|일|분|시간|months?|years?|days?|hours?|minutes?")
    ]
}

public struct GroundedAnswer: Sendable {
    public let state: GroundedAnswerState
    public let title: String
    public let summary: String
    public let highlights: [EvidenceHighlight]
    public let snippets: [EvidenceSnippet]
    public let confidenceLabel: String
    public let sourceCount: Int
    public let footerNote: String

    // Only the rule-selected sentence may be rephrased. Exact quotations,
    // alternatives and refusals retain their original presentation.
    internal var rephrasingSource: String? = nil
}

/// Bounded quotation delivery for literal scalar questions. This is not a
/// semantic parser: unsupported syntax keeps the original answer path. A
/// supported delivery never sends an isolated cell to sentence/facet admission.
struct ExactEvidenceDelivery {
    private struct Span: Equatable {
        let start: Int
        let end: Int
        let text: String
    }
    private struct Source {
        let id: UUID
        let documentID: UUID
        let documentTitle: String
        let title: String
        let citation: String
        let body: Data
    }
    private struct Line {
        let span: Span
        let text: String
        let headings: [Int]
    }
    private struct Unit {
        let source: Int
        let spans: [Span]
        let context: [Span]
        let scalarKey: [String]?
        let focus: String
        let hasValue: Bool
        let rank: [Int]
        let identity: String
    }
    private let query: Data
    private let sources: [Source]
    private let selected: [Unit]
    private let notFound: Bool
    private let invalid: Bool

    private init(query: String, sources: [Source], selected: [Unit], notFound: Bool, invalid: Bool = false) {
        self.query = Data(query.utf8)
        self.sources = sources
        self.selected = selected
        self.notFound = notFound
        self.invalid = invalid
    }

    static func prepare(
        query: String, results: [DocumentSearchResult], sourceChunks: [DocumentChunk]
    ) -> ExactEvidenceDelivery? {
        // Admit complete scalar queries while keeping conditional and compound queries on the existing path.
        let ratedPowerModel = captures(
            #"^(?:([a-z]{1,12}[-_]?\d{1,6}[a-z]?)\s+rated\s+power|what\s+is\s+the\s+rated\s+power\s+of\s+([a-z]{1,12}[-_]?\d{1,6}[a-z]?))\s*[?？]?\s*$"#,
            query
        )?.first
        let request = captures(#"^(.+?)(?:은|는)\s*(?:얼마인가요|몇\s*[가-힣]+인가요)[?？]?\s*$"#, query)
        guard let stem = request?.first ?? ratedPowerModel,
              !has(#"방법|절차|주의|경고|금지|해도|괜찮|하지\s*말|어떻게|빼|줄이|늘리|올리|내리|교체|설치|고장|수리|누출|\bhow\b|\b(?:can|may|should)\s+i\b|warning|allowed|safe|reduce|increase|remove|아니|않|없는|없나요|못|\bnot\b|\bnever\b|그리고|및|[,;]|(?:와|과)\s+"#, query),
              !results.isEmpty else { return nil }
        let widthRequest = ExplicitWidthRequest(query: query)
        var subject: String?
        if let particle = stem.range(of: "의 ", options: .backwards) {
            var prefix = String(stem[..<particle.lowerBound])
            if let condition = prefix.range(of: "에서", options: .backwards) {
                prefix = String(prefix[condition.upperBound...])
            }
            subject = prefix.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let queryModels = models(query)
        // One pass over the caller's chunk list, keeping only the chunks
        // the results reference. Filtering the whole library once per
        // result made a scalar question cost results x library; the
        // duplicate set preserves the exactly-one-original rule below.
        let wantedIDs = Set(results.map { $0.chunk.id })
        var originals: [UUID: DocumentChunk] = [:]
        var duplicatedIDs = Set<UUID>()
        for chunk in sourceChunks where wantedIDs.contains(chunk.id) {
            if originals[chunk.id] == nil {
                originals[chunk.id] = chunk
            } else {
                duplicatedIDs.insert(chunk.id)
            }
        }
        var sources: [Source] = []
        var sawTable = false
        var candidates: [Candidate] = []
        var units: [Unit] = []
        var seen = Set<UUID>()
        var byteCount = 0
        for result in results where seen.insert(result.chunk.id).inserted {
            let chunk = result.chunk
            guard !duplicatedIDs.contains(chunk.id), let original = originals[chunk.id],
                  original.documentID == chunk.documentID,
                  original.pageNumber == chunk.pageNumber, original.ordinal == chunk.ordinal,
                  original.sourceLineStart == chunk.sourceLineStart, original.sourceLineEnd == chunk.sourceLineEnd,
                  (chunk.pageNumber > 0 || chunk.sourceLineRange != nil),
                  Data(original.body.utf8) == Data(chunk.body.utf8),
                  Data(original.title.utf8) == Data(chunk.title.utf8),
                  Data(original.documentTitle.utf8) == Data(chunk.documentTitle.utf8) else {
                return ExactEvidenceDelivery(query: query, sources: [], selected: [], notFound: true, invalid: true)
            }
            byteCount += chunk.body.utf8.count
            guard byteCount <= 65_536,
                  !has(#"```|~~~|<[/!A-Za-z]|\\\||`"#, chunk.body),
                  let parsed = parse(chunk.body, allowTSV: chunk.isTextSource, allowRatedPowerTable: ratedPowerModel != nil)
            else {
                // Never reinterpret a broken table as free-form prose.
                if chunk.body.contains("|") || (chunk.isTextSource && chunk.body.contains("\t")) {
                    return ExactEvidenceDelivery(query: query, sources: [], selected: [], notFound: true, invalid: true)
                }
                return nil
            }
            sawTable = sawTable || !parsed.tableLines.isEmpty
            let sourceIndex = sources.count
            sources.append(Source(id: chunk.id, documentID: chunk.documentID,
                                  documentTitle: chunk.documentTitle, title: chunk.title,
                                  citation: result.citation, body: Data(chunk.body.utf8)))
            for fact in parsed.facts {
                let label = fact.label.replacingOccurrences(of: #"\([^)]*\)"#, with: "", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if let ratedPowerModel {
                    if fact.isTable, label.caseInsensitiveCompare("Rated Power") == .orderedSame,
                       fact.rowKey.caseInsensitiveCompare(ratedPowerModel) == .orderedSame {
                        candidates.append(Candidate(source: sourceIndex, parsed: parsed, fact: fact, label: label))
                    }
                } else if widthRequest != nil ? ExplicitWidthRequest.isWidthLabel(label) : literal(label, in: query) {
                    candidates.append(Candidate(source: sourceIndex, parsed: parsed, fact: fact, label: label))
                }
            }
        }
        // Resolve the longest literal requested label before owner/value
        // filtering, so a shorter numeric attribute cannot replace its miss.
        guard let longest = candidates.map({ compact($0.label).count }).max() else {
            guard widthRequest != nil || sawTable else { return nil }
            return ExactEvidenceDelivery(query: query, sources: sources, selected: [], notFound: true)
        }
        // Width aliases are one attribute: "전폭" must not outrank another
        // explicitly requested owner's shorter "폭" before owner admission.
        for candidate in candidates where widthRequest != nil || compact(candidate.label).count == longest {
            let fact = candidate.fact
            let parsed = candidate.parsed
            let sourceIndex = candidate.source
            let source = sources[sourceIndex]
            if fact.isTable, let subject, compact(fact.rowKey) != compact(subject) { continue }
            if let widthRequest, !widthRequest.matchesOwner(fact.owner ?? fact.rowKey) { continue }
            // Multi-clause/owner syntax needs the existing safety path;
            // lexical ownership hints do not settle its semantics.
            if let owner = fact.owner,
               owner.count > 128 || has(#"[.!?;]|이며|이고|반면"#, owner) { return nil }
            let headingText = fact.headings.map { parsed.lines[$0].text }.joined(separator: "\n")
            let primaryModels = models(fact.owner ?? fact.rowKey)
            let effectiveModels = primaryModels.isEmpty ? models(headingText) : primaryModels
            if let owner = fact.owner {
                guard literal(owner, in: query) else { continue }
            } else if !fact.isTable {
                // A title/body literal supplies quotation context, not
                // inferred ownership or a synthesized scalar assertion.
                guard let subject, !subject.isEmpty,
                      literal(subject, in: String(decoding: source.body, as: UTF8.self))
                        || literal(subject, in: source.documentTitle) else { continue }
            }
            if !fact.isTable,
               has(#"의\s|[.!?;]\s+|이며|이고|반면|\band\b"#, fact.value) { return nil }
            // Keep missing-value target rows while ranking; another row's
            // number must not win by making the requested row disappear.
            let measurement = fact.isTable ? tableMeasurement(fact, label: candidate.label) : fact.value
            let hasValue = measurement != nil && has(#"(?<![A-Za-z0-9])[-+]?\d+(?:[.,]\d+)*"#, fact.value)
                && !has(#"미기재|기재\s*없|명시\s*없|확인\s*불가|(?:기재|명시|표기|제공)(?:하|되|되어)?지?\s*(?:않|없|못)|not\s+(?:listed|specified|available)|\bn/?a\b"#, fact.value)
                && (widthRequest == nil || ExplicitWidthRequest.hasLengthValue(
                    fact.value, tableLabel: fact.isTable ? fact.label : nil))

            let modelRank = queryModels.isEmpty || effectiveModels.isEmpty ? 0
                : (queryModels.isSubset(of: effectiveModels) ? 1 : -1)
            let ownerRank = literal(fact.owner ?? fact.rowKey, in: query) ? 1 : 0
            let contextRank = tokens(headingText).filter { compact(query).contains(compact($0)) }.count
            let context = parsed.lines.enumerated().compactMap { index, line -> Span? in
                guard !parsed.tableLines.contains(index), !line.text.trimmingCharacters(in: .whitespaces).isEmpty,
                      !has(#"^(.+?)의 (.+?)(?:은|는) |[:：]"#, line.text),
                      line.headings.count <= fact.headings.count,
                      Array(fact.headings.prefix(line.headings.count)) == line.headings else { return nil }
                return line.span
            }
            let identity = source.id.uuidString + "\n" + fact.spans.map(\.text).joined(separator: "\n") + "\n" + headingText
            let owner = compact(fact.owner ?? fact.rowKey)
            let scalarKey = owner.isEmpty ? nil : [owner, compact(candidate.label), compact(headingText)]
            units.append(Unit(source: sourceIndex, spans: fact.spans, context: context,
                              scalarKey: scalarKey, focus: measurement ?? fact.value, hasValue: hasValue,
                              rank: [modelRank, ownerRank, contextRank],
                              identity: identity))
        }
        if units.isEmpty, subject == nil { return nil }
        guard let best = units.map(\.rank).max(by: { $0.lexicographicallyPrecedes($1) }) else {
            return ExactEvidenceDelivery(query: query, sources: sources, selected: [], notFound: true)
        }
        guard best[0] >= 0 else {
            return ExactEvidenceDelivery(query: query, sources: sources, selected: [], notFound: true)
        }
        // Keep all equally qualified alternatives. Duplicate identical source
        // facts are one quote; different rows/conditions remain distinct.
        var identities = Set<String>()
        let selected = units.filter { $0.rank == best && identities.insert($0.identity).inserted }
        guard selected.contains(where: \.hasValue) else {
            return ExactEvidenceDelivery(query: query, sources: sources, selected: selected, notFound: true)
        }
        return ExactEvidenceDelivery(query: query, sources: sources, selected: selected, notFound: false)
    }

    // Only compare the same explicit owner, attribute and heading.
    // Unrelated table rows and qualified values remain separate choices.
    var hasConflictingMeasurements: Bool {
        guard selected.count > 1 else { return false }
        var values: [[String]: String] = [:]
        for unit in selected where unit.hasValue {
            guard let key = unit.scalarKey,
                  let parts = Self.captures(#"^\s*([+\-−]?\d+(?:[.,]\d+)?)\s*([a-z%°℃]+|개월|시간|분|초|원|만원|년|일)(?:입니다|이다)?[.]?\s*$"#, unit.focus),
                  parts.count == 2 else { continue }
            let measurement = parts[0] + parts[1].lowercased()
            if let previous = values[key], previous != measurement { return true }
            values[key] = measurement
        }
        return false
    }

    func render(query: String, results: [DocumentSearchResult]) -> GroundedAnswer {
        var resultsByID: [UUID: [DocumentSearchResult]] = [:]
        for result in results {
            resultsByID[result.chunk.id, default: []].append(result)
        }
        let valid = !invalid && self.query == Data(query.utf8)
            && Set(results.map { $0.chunk.id }) == Set(sources.map(\.id)) && sources.allSatisfy { source in
            let matches = resultsByID[source.id] ?? []
            return !matches.isEmpty && matches.allSatisfy {
                $0.chunk.documentID == source.documentID && Data($0.chunk.body.utf8) == source.body
                    && Data($0.chunk.documentTitle.utf8) == Data(source.documentTitle.utf8)
                    && Data($0.chunk.title.utf8) == Data(source.title.utf8) && $0.citation == source.citation
            }
        } && selected.allSatisfy { unit in
            guard sources.indices.contains(unit.source) else { return false }
            let bytes = sources[unit.source].body
            return (unit.spans + unit.context).allSatisfy { span in
                span.start >= 0 && span.end >= span.start && span.end <= bytes.count
                    && Data(bytes[span.start..<span.end]) == Data(span.text.utf8)
            }
        }
        guard valid else {
            return GroundedAnswer(state: .insufficientEvidence, title: "요청한 값을 확인하지 못했습니다",
                summary: "검색된 원문에서 요청한 대상·속성의 값을 확인하지 못했습니다.",
                highlights: [], snippets: [], confidenceLabel: "미발견", sourceCount: 0,
                footerNote: "검색된 본문 범위의 미발견이며, 문서 전체에 값이 없다는 뜻은 아닙니다.")
        }
        let blocks = selected.map { unit -> String in
            var seen = Set<SpanKey>()
            let exactSpans = (unit.spans + unit.context).filter {
                seen.insert(SpanKey(start: $0.start, end: $0.end)).inserted
            }.sorted { $0.start < $1.start }
            return exactSpans.map(\.text).joined(separator: "\n")
        }
        let ids = Set(selected.map { sources[$0.source].id })
        let snippets = sources.filter { ids.contains($0.id) }.map { source in
            EvidenceSnippet(title: source.title, body: String(decoding: source.body, as: UTF8.self),
                            citation: source.citation, sourceChunkID: source.id)
        }
        if notFound || selected.isEmpty {
            let quotation = blocks.isEmpty ? "" : "\n\n요청한 대상·속성이 언급된 원문입니다.\n\n" + blocks.joined(separator: "\n\n")
            return GroundedAnswer(state: .insufficientEvidence, title: "요청한 값을 확인하지 못했습니다",
                summary: "검색된 원문에서 요청한 대상·속성의 값을 확인하지 못했습니다." + quotation,
                highlights: [], snippets: snippets, confidenceLabel: "미발견", sourceCount: ids.count,
                footerNote: "검색된 본문 범위의 미발견이며, 문서 전체에 값이 없다는 뜻은 아닙니다.")
        }
        let multiple = selected.count > 1
        return GroundedAnswer(state: .grounded,
            title: multiple ? "대상·조건을 선택해 주세요" : "관련 원문을 확인했습니다",
            summary: (multiple ? "관련 원문에 다음 대안이 있습니다. 어느 대상·조건을 말씀하시나요?\n\n" : "관련 원문입니다.\n\n")
                + blocks.joined(separator: "\n\n"),
            highlights: blocks.map { EvidenceHighlight(category: .reference, label: "원문·조건", text: $0) },
            snippets: snippets, confidenceLabel: "원문 확인", sourceCount: ids.count,
            footerNote: "인용은 검색된 원문의 대상·행·열·조건과 함께 표시합니다.")
    }

    private struct SpanKey: Hashable { let start: Int; let end: Int }
    private struct Fact {
        let label: String
        let owner: String?
        let rowKey: String
        let value: String
        let spans: [Span]
        let headings: [Int]
        let isTable: Bool
    }
    private struct Parsed { let lines: [Line]; let facts: [Fact]; let tableLines: Set<Int> }
    private struct Candidate { let source: Int; let parsed: Parsed; let fact: Fact; let label: String }

    // A bare number inherits a unit only from its own column.
    // Keep the original spans for display and use this form for comparison.
    private static func tableMeasurement(_ fact: Fact, label: String) -> String? {
        let allowed: Set<String>
        switch compact(label) {
        case "출력", "정격출력", "power", "ratedpower": allowed = ["w", "kw"]
        case "무게", "중량", "weight", "mass": allowed = ["g", "kg", "mg"]
        case "전압", "입력전압", "voltage": allowed = ["v", "mv", "kv"]
        case "압력", "공기압", "pressure": allowed = ["pa", "kpa", "bar", "psi"]
        case "폭", "전폭", "너비", "높이", "width", "height": allowed = ["mm", "cm", "m"]
        default: return fact.value
        }
        guard let parts = captures(#"^([+\-−]?\d+(?:[.,]\d+)*)\s*([a-z]*)$"#, fact.value) else { return nil }
        let header = captures(#"\(\s*([a-z]+)\s*\)"#, fact.label)?.first?.lowercased()
        let cell = parts[1].lowercased()
        let unit = cell.isEmpty ? header : cell
        guard let unit, allowed.contains(unit), header == nil || header == unit else { return nil }
        return parts[0] + " " + unit
    }

    private static func validHeader(_ cells: [String]) -> Bool {
        let keys = cells.map {
            compact($0.replacingOccurrences(of: #"\([^)]*\)"#, with: "", options: .regularExpression))
        }
        return keys.count > 1 && !keys.contains("") && Set(keys).count == keys.count
    }

    private static func parse(_ text: String, allowTSV: Bool, allowRatedPowerTable: Bool) -> Parsed? {
        var lines: [Line] = []
        var stack: [(level: Int, line: Int)] = []
        var offset = 0
        for part in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let body = String(part)
            let end = offset + body.utf8.count
            let hasNewline = end < text.utf8.count
            let raw = body + (hasNewline ? "\n" : "")
            let content = body.trimmingCharacters(in: .newlines)
            if let heading = captures(#"^(#{1,6})\s+(.+)$"#, content) {
                while let last = stack.last, last.level >= heading[0].count { stack.removeLast() }
                stack.append((heading[0].count, lines.count))
            }
            lines.append(Line(span: Span(start: offset, end: offset + raw.utf8.count, text: raw),
                              text: content, headings: stack.map(\.line)))
            offset += raw.utf8.count
        }
        var facts: [Fact] = []
        var tableLines = Set<Int>()
        var index = 0
        while index < lines.count {
            let line = lines[index]
            // Plain UTF-8 TSV: preserve exact header/row spans; never rewrite
            // the stored original into Markdown or synthesize a cell quotation.
            if allowTSV && line.text.contains("\t") {
                let header = line.text.components(separatedBy: "\t").map { $0.trimmingCharacters(in: .whitespaces) }
                guard validHeader(header) else { return nil }
                tableLines.insert(index)
                var row = index + 1
                while row < lines.count, lines[row].text.contains("\t") {
                    let values = lines[row].text.components(separatedBy: "\t").map { $0.trimmingCharacters(in: .whitespaces) }
                    guard values.count == header.count, !values[0].isEmpty else { return nil }
                    tableLines.insert(row)
                    for column in 1..<header.count where !allowRatedPowerTable || header[0].lowercased() == "model" {
                        facts.append(Fact(label: header[column], owner: nil, rowKey: values[0], value: values[column],
                            spans: [line.span, lines[row].span], headings: lines[row].headings, isTable: true))
                    }
                    row += 1
                }
                guard row > index + 1 else { return nil }
                index = row
                continue
            }
            if line.text.contains("|") {
                let plainHeader = plainPipeCells(line.text)
                let plainKeys = plainHeader.map { $0.lowercased() }
                let plainPowerTable = allowRatedPowerTable && plainKeys.first == "model"
                    && plainKeys.contains("rated power") && plainKeys.allSatisfy { !$0.isEmpty }
                    && Set(plainKeys).count == plainKeys.count
                let header: [String]
                let headerSpan: Span
                let firstRow: Int
                if plainPowerTable {
                    guard validHeader(plainHeader) else { return nil }
                    header = plainHeader
                    headerSpan = line.span
                    firstRow = index + 1
                } else {
                    guard let markdownHeader = cells(line.text), validHeader(markdownHeader), index + 1 < lines.count,
                          let separator = cells(lines[index + 1].text), separator.count == markdownHeader.count,
                          separator.allSatisfy({ has(#"^:?-{3,}:?$"#, $0) }) else { return nil }
                    header = markdownHeader
                    headerSpan = Span(start: line.span.start, end: lines[index + 1].span.end,
                                      text: line.span.text + lines[index + 1].span.text)
                    firstRow = index + 2
                }
                tableLines.formUnion(index..<firstRow)
                var row = firstRow
                while row < lines.count, lines[row].text.contains("|") {
                    let values = plainPowerTable ? plainPipeCells(lines[row].text) : cells(lines[row].text)
                    guard let values, values.count == header.count, !values[0].isEmpty else { return nil }
                    tableLines.insert(row)
                    for column in 1..<header.count where !allowRatedPowerTable || header[0].lowercased() == "model" {
                        facts.append(Fact(label: header[column], owner: nil, rowKey: values[0], value: values[column],
                            spans: [headerSpan, lines[row].span], headings: lines[row].headings, isTable: true))
                    }
                    row += 1
                }
                guard row > firstRow else { return nil }
                index = row
                continue
            }
            let stripped = line.text.trimmingCharacters(in: .whitespaces)
            if let declaration = captures(#"^(.+?)의 (.+?)(?:은|는) (.*)$"#, stripped) {
                facts.append(Fact(label: declaration[1], owner: declaration[0], rowKey: "", value: declaration[2],
                                  spans: [line.span], headings: line.headings, isTable: false))
            } else if let colon = stripped.firstIndex(of: ":") {
                facts.append(Fact(label: String(stripped[..<colon]), owner: nil, rowKey: "",
                                  value: String(stripped[stripped.index(after: colon)...]),
                                  spans: [line.span], headings: line.headings, isTable: false))
            }
            index += 1
        }
        return Parsed(lines: lines, facts: facts, tableLines: tableLines)
    }

    private static func plainPipeCells(_ text: String) -> [String] {
        text.components(separatedBy: "|").map { $0.trimmingCharacters(in: .whitespaces) }
    }

    private static func cells(_ text: String) -> [String]? {
        let text = text.trimmingCharacters(in: .whitespaces)
        guard text.hasPrefix("|"), text.hasSuffix("|") else { return nil }
        return String(text.dropFirst().dropLast()).components(separatedBy: "|").map {
            $0.trimmingCharacters(in: .whitespaces)
        }
    }
    private static func compact(_ text: String) -> String { text.lowercased().filter { !$0.isWhitespace } }

    /// Whether `phrase` occurs in `text` as a literal, ignoring case and
    /// any whitespace between its characters, bounded by a non-letter/
    /// non-number (or a Korean particle after it). This used to build a
    /// regular expression with `\s*` between every character of the
    /// phrase and compile it per candidate: the phrase comes from chunk
    /// labels, owners, and row keys, so a long or repetitive label paid
    /// a huge pattern compile per fact and could backtrack over
    /// repetitive text. Matching the phrase against the text's
    /// non-whitespace characters is the same test — gaps between
    /// consecutive matched characters are whitespace by construction —
    /// and a Knuth-Morris-Pratt scan keeps it linear in both lengths.
    private static func literal(_ phrase: String, in text: String) -> Bool {
        let needle = Array(compact(phrase))
        guard needle.count >= 2 else { return false }
        let haystack = Array(text.lowercased())
        var filtered: [Character] = []
        var positions: [Int] = []
        filtered.reserveCapacity(haystack.count)
        positions.reserveCapacity(haystack.count)
        for (index, character) in haystack.enumerated() where !character.isWhitespace {
            filtered.append(character)
            positions.append(index)
        }
        guard needle.count <= filtered.count else { return false }

        var failure = [Int](repeating: 0, count: needle.count)
        var length = 0
        for index in 1..<needle.count {
            while length > 0 && needle[index] != needle[length] {
                length = failure[length - 1]
            }
            if needle[index] == needle[length] { length += 1 }
            failure[index] = length
        }

        var matched = 0
        for index in filtered.indices {
            while matched > 0 && filtered[index] != needle[matched] {
                matched = failure[matched - 1]
            }
            if filtered[index] == needle[matched] { matched += 1 }
            guard matched == needle.count else { continue }
            let start = positions[index - needle.count + 1]
            let end = positions[index] + 1
            if hasLiteralBoundaries(haystack, start: start, end: end) { return true }
            matched = failure[matched - 1]
        }
        return false
    }

    private static func hasLiteralBoundaries(_ haystack: [Character], start: Int, end: Int) -> Bool {
        if start > 0 {
            let before = haystack[start - 1]
            if before.isLetter || before.isNumber { return false }
        }
        guard end < haystack.count else { return true }
        let next = haystack[end]
        if !next.isLetter && !next.isNumber { return true }
        // A particle attached directly to the phrase is a boundary,
        // the same allowance the regular expression made.
        let particles = ["의", "은", "는", "을", "를", "에서", "에게", "으로", "로", "에", "와", "과"]
        let suffix = haystack[end...]
        return particles.contains { particle in
            let characters = Array(particle)
            return suffix.count >= characters.count
                && Array(suffix.prefix(characters.count)) == characters
        }
    }
    private static func has(_ pattern: String, _ text: String) -> Bool {
        text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }
    private static func captures(_ pattern: String, _ text: String) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text)) else { return nil }
        return (1..<match.numberOfRanges).compactMap {
            Range(match.range(at: $0), in: text).map { String(text[$0]) }
        }
    }
    private static func tokens(_ text: String) -> [String] {
        matches(#"[0-9]+(?:\.[0-9]+)?[a-z%°℃]*|[a-z]+[0-9]*|[가-힣]{2,}"#, text)
    }
    private static func models(_ text: String) -> Set<String> {
        Set(matches(#"(?<![a-z0-9])[a-z]+[0-9]+[a-z0-9-]*(?![a-z0-9])"#, text).map { $0.lowercased() })
    }
    private static func matches(_ pattern: String, _ text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return [] }
        return regex.matches(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text)).compactMap {
            Range($0.range, in: text).map { String(text[$0]) }
        }
    }
}

enum GroundedAnswerService {
    static func sample(from response: AssistantResponsePreview) -> GroundedAnswer {
        GroundedAnswer(
            state: .sample,
            title: response.title,
            summary: response.summary,
            highlights: response.highlights,
            snippets: response.snippets,
            confidenceLabel: "Demo",
            sourceCount: response.snippets.count,
            footerNote: "아직 내 문서가 없어서 샘플 답변으로 사용 흐름을 보여줍니다."
        )
    }

    static func answer(
        query: String,
        rewrite: QueryRewritePreview,
        results: [DocumentSearchResult],
        documentCount: Int,
        exactEvidence: ExactEvidenceDelivery? = nil
    ) -> GroundedAnswer {
        guard documentCount > 0 else {
            return GroundedAnswer(
                state: .noDocuments,
                title: "먼저 문서를 추가해 주세요",
                summary: "보관함에 PDF를 넣으면 AgentDoc이 문서를 청크로 나누고, 질문에 맞는 근거를 찾아 답변을 구성합니다.",
                highlights: [
                    EvidenceHighlight(category: .actionRequired, label: "다음 행동", text: "문서 탭에서 PDF 가져오기"),
                    EvidenceHighlight(category: .reference, label: "지원 형식", text: "현재는 텍스트 레이어가 있는 PDF를 우선 지원")
                ],
                snippets: [],
                confidenceLabel: "대기",
                sourceCount: 0,
                footerNote: "문서가 추가되기 전에는 실제 근거 답변을 만들지 않습니다."
            )
        }

        // A prepared bundle owns its validation/failure state. Never send an
        // invalid bundle through the first-statement legacy path.
        if let exactEvidence {
            if exactEvidence.hasConflictingMeasurements {
                return insufficientAnswer(query: query, rewrite: rewrite, documentCount: documentCount)
            }
            let requestedQuery = rewrite.originalQuery == query ? rewrite.requestQuery : query
            return exactEvidence.render(query: requestedQuery, results: results)
        }

        guard results.isEmpty == false else {
            return insufficientAnswer(query: query, rewrite: rewrite, documentCount: documentCount)
        }

        let request = EvidenceRequest(query: query, rewrite: rewrite)
        let candidates = results.lazy.compactMap { result -> (DocumentSearchResult, String)? in
            guard request.accepts(result.chunk) else { return nil }
            var statements = evidenceSegments(from: result.chunk.body)
            if request.requestsMultipleAttributes { statements.append(result.chunk.body) }
            let eligible = statements.filter { request.acceptsStatement($0, chunk: result.chunk) }
            let conditionalAligned = request.conditionalActionStatements(in: eligible)
            let actionAligned = request.methodAlignedStatements(in: conditionalAligned)
            guard let statement = bestSentence(in: actionAligned, matching: request.terms, request: request) else { return nil }
            return (result, statement)
        }
        var iterator = candidates.makeIterator()
        guard let (selected, firstEvidence) = iterator.next() else {
            return insufficientAnswer(query: query, rewrite: rewrite, documentCount: documentCount)
        }
        if request.asksUnscopedWarrantyPeriod, let months = request.warrantyMonths(in: firstEvidence) {
            while let (other, statement) = iterator.next() {
                guard other.chunk.documentID != selected.chunk.documentID,
                      let otherMonths = request.warrantyMonths(in: statement),
                      otherMonths != months else { continue }
                return GroundedAnswer(
                    state: .insufficientEvidence,
                    title: "어떤 제품의 보증 기간인가요?",
                    summary: "문서마다 보증 기간이 다릅니다. 문서 이름이나 제품명을 넣어 다시 질문해 주세요.",
                    highlights: [], snippets: [], confidenceLabel: "대상 확인 필요", sourceCount: 0,
                    footerNote: "보증 기간이 다른 문서 중 하나를 임의로 선택하지 않습니다."
                )
            }
        }
        if request.requiresUniqueCondition {
            while let (_, next) = iterator.next() {
                guard next == firstEvidence else {
                    return insufficientAnswer(query: query, rewrite: rewrite, documentCount: documentCount)
                }
            }
        }
        if let scope = request.cancellationFeeScope {
            switch EvidenceRequest.cancellationFeeEvidence(
                in: evidenceSegments(from: selected.chunk.body), scope: scope
            ) {
            case .notApplicable: break
            case .conflicting:
                return GroundedAnswer(
                    state: .insufficientEvidence,
                    title: "취소 수수료 조건을 확인해 주세요",
                    summary: "문서에 같은 취소 시점의 수수료가 서로 다르게 적혀 있어 하나를 정할 수 없습니다.",
                    highlights: [], snippets: snippets(from: [selected]),
                    confidenceLabel: "원문 확인 필요", sourceCount: 1,
                    footerNote: "참고 문단에서 적용되는 조건이나 정책을 확인해 주세요."
                )
            case let .alternatives(before, dayOf):
                let alternatives = [before, dayOf]
                return GroundedAnswer(
                    state: .grounded,
                    title: "취소 시점별 수수료",
                    summary: "취소하는 시점에 따라 수수료가 다릅니다.\n\n" + alternatives.joined(separator: "\n"),
                    highlights: alternatives.map { EvidenceHighlight(category: .condition, label: "원문·조건", text: $0) },
                    snippets: snippets(from: [selected]), confidenceLabel: "원문 확인", sourceCount: 1,
                    footerNote: "두 경우의 수수료를 문서에 적힌 조건과 함께 표시합니다."
                )
            }
        }
        let topResults = [selected]
        let sourceCount = 1

        return GroundedAnswer(
            state: .grounded,
            title: title(for: rewrite, topResult: topResults.first),
            summary: firstEvidence,
            highlights: highlights(from: firstEvidence, rewrite: rewrite, request: request),
            snippets: snippets(from: topResults),
            confidenceLabel: rewrite.confidenceLabel,
            sourceCount: sourceCount,
            footerNote: "답변은 위 참고 문단 안에서 확인된 내용만 사용합니다.",
            rephrasingSource: firstEvidence
        )
    }

    private static func insufficientAnswer(
        query: String,
        rewrite: QueryRewritePreview,
        documentCount: Int
    ) -> GroundedAnswer {
        let searchText = rewrite.normalizedQuery.isEmpty ? query : rewrite.normalizedQuery

        return GroundedAnswer(
            state: .insufficientEvidence,
            title: "문서 근거를 찾지 못했습니다",
            summary: "\(documentCount)개 문서에서 질문에 답할 근거를 찾지 못했습니다. 문서 이름이나 핵심 단어를 넣어 다시 질문해 보세요.",
            highlights: [
                EvidenceHighlight(category: .reference, label: "표준 질의", text: searchText),
                EvidenceHighlight(category: .actionRequired, label: "다음 시도", text: "문서 이름, 제품명, 핵심 명사를 함께 입력"),
                EvidenceHighlight(category: .condition, label: "개선 후보", text: "이 검색어는 이후 사용자 표현 사전 후보로 기록할 수 있습니다.")
            ],
            snippets: [
                EvidenceSnippet(
                    title: "검색 기준",
                    body: rewrite.explanation,
                    citation: "AgentDoc 질문 의도 분석"
                )
            ],
            confidenceLabel: rewrite.confidenceLabel,
            sourceCount: 0,
            footerNote: "AgentDoc은 근거가 부족할 때 추측 답변을 만들지 않습니다."
        )
    }

    private static func title(
        for rewrite: QueryRewritePreview,
        topResult: DocumentSearchResult?
    ) -> String {
        if let topResult {
            return "\(rewrite.intentLabel) · \(topResult.chunk.documentTitle)"
        }

        return "\(rewrite.intentLabel) 답변"
    }

    private static func highlights(
        from text: String,
        rewrite: QueryRewritePreview,
        request: EvidenceRequest
    ) -> [EvidenceHighlight] {
        var highlights: [EvidenceHighlight] = []

        if let metric = request.preferredMetric(in: text) {
            highlights.append(EvidenceHighlight(category: .metric, label: "수치", text: metric))
        }

        if let warning = sentence(
            containingAny: ["경고", "주의", "위험", "반드시", "유의"],
            in: text
        ) {
            highlights.append(EvidenceHighlight(category: .warning, label: "주의", text: warning))
        }

        if let forbidden = evidenceSegments(from: text).first(where: { EvidenceRequest.isForbidden($0) }) {
            highlights.append(EvidenceHighlight(category: .actionForbidden, label: "하지 말 것", text: forbidden))
        }

        if EvidenceRequest.isRequired(text) {
            highlights.append(EvidenceHighlight(category: .actionRequired, label: "해야 함", text: text))
        }

        if let condition = sentence(
            containingAny: ["경우", "때", "전", "후", "이상", "이하", "조건"],
            in: text
        ) {
            highlights.append(EvidenceHighlight(category: .condition, label: "조건", text: condition))
        }

        if highlights.isEmpty {
            let referenceText = rewrite.requiredTerms.isEmpty
                ? "검색 결과 문단을 참고해 답변을 구성했습니다."
                : "\(rewrite.requiredTerms.prefix(4).joined(separator: ", ")) 문맥을 기준으로 근거를 확인했습니다."
            highlights.append(EvidenceHighlight(category: .reference, label: "참고", text: referenceText))
        }

        return Array(highlights.prefix(5))
    }

    private static func snippets(from results: [DocumentSearchResult]) -> [EvidenceSnippet] {
        results.map { result in
            EvidenceSnippet(
                title: result.chunk.title,
                body: result.chunk.body,
                citation: result.citation,
                sourceChunkID: result.chunk.id
            )
        }
    }

    private static func bestSentence(
        in candidates: [String],
        matching terms: [String],
        request: EvidenceRequest
    ) -> String? {

        let normalizedTerms = terms
            .map(SearchTextNormalizer.normalize)
            .filter { $0.isEmpty == false }

        let bestCandidate = candidates.enumerated().max { lhs, rhs in
            let leftScore = sentenceScore(lhs.element, terms: normalizedTerms) + request.statementScore(lhs.element)
            let rightScore = sentenceScore(rhs.element, terms: normalizedTerms) + request.statementScore(rhs.element)
            if leftScore == rightScore {
                return lhs.offset > rhs.offset
            }
            return leftScore < rightScore
        }?.element

        return bestCandidate
    }

    private static func sentenceScore(_ sentence: String, terms: [String]) -> Int {
        let normalized = SearchTextNormalizer.normalize(sentence)
        var score = terms.reduce(into: 0) { partialResult, term in
            if normalized.contains(term) {
                partialResult += 4
            }
        }

        if !EvidenceRequest.metrics(in: sentence).isEmpty {
            score += 8
        }

        if sentence.count >= 18 && sentence.count <= 180 {
            score += 1
        }

        return score
    }

    private static func evidenceSegments(from text: String) -> [String] {
        let sentenceSeparated = text.replacingOccurrences(
            of: #"(?<=[.!?])\s+"#,
            with: "\u{001F}",
            options: .regularExpression
        )
        return sentenceSeparated.components(separatedBy: "\u{001F}")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.count > 12 }
    }

    private static func sentence(
        containingAny terms: [String],
        in text: String
    ) -> String? {
        let candidates = evidenceSegments(from: text)

        for candidate in candidates where candidate.isEmpty == false {
            if terms.contains(where: { candidate.localizedCaseInsensitiveContains($0) }) {
                return candidate
            }
        }

        return nil
    }

}

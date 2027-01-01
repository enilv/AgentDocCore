import Foundation

/// A retrieval hint only. Source admission and citations still belong to the answer layer.
struct RequestedSpecification {
    let cacheKey: Int
    private let expression: NSRegularExpression

    init?(query: String) {
        let query = query.lowercased()
        // Operational and permission questions must not lose their safety instructions.
        guard query.range(of: #"방법|절차|주의|경고|금지|해도|괜찮|하지\s*말|어떻게|빼|줄이|늘리|올리|내리|교체|설치|고장|수리|누출|\bhow\b|\b(?:can|may|should)\s+i\b|warning|allowed|safe|reduce|increase|remove"#,
                          options: .regularExpression) == nil else { return nil }
        let number = #"[+\-−]?\d+(?:[.,]\d+)?\s*"#
        let fields: [(String, String, String)] = [
            (#"공기압|압력|pressure|바람"#, #"공기압|압력|pressure"#,
             number + #"(?:kpa|psi|bar)(?![a-z])|\d{3}\s*\(\s*\d{2}\s*\)"#),
            (#"규격|사이즈|specification|\bsize\b"#, #"규격|형식|치수|크기|specification|\bsize\b|dimensions?"#,
             #"\d{3}\s*/\s*\d{2}\s*r\s*\d{2}\b|"# + number + #"(?:mm|cm|inch|인치)"#),
            (#"출력|\bpower\b|와트"#, #"출력|output|power"#, number + #"(?:kw|w)(?![a-z])"#),
            (#"무게|중량|\bweight\b"#, #"무게|중량|weight"#, number + #"kg(?![a-z])"#),
            (#"용량|\bcapacity\b"#, #"용량|capacity"#, number + #"(?:kwh|wh|mah|ah|ml|l|ℓ)(?![a-z])"#),
            (#"전폭|너비|\bwidth\b"#, #"전폭|너비|폭|width"#, number + #"(?:mm|cm|m)(?![a-z])"#),
            (#"전고|높이|\bheight\b"#, #"전고|높이|height"#, number + #"(?:mm|cm|m)(?![a-z])"#)
        ]
        guard let index = fields.firstIndex(where: { query.range(of: $0.0, options: .regularExpression) != nil }) else { return nil }
        let field = fields[index]
        let pattern = "(?:" + field.1 + #")[^.!?;]{0,180}?(?:"# + field.2 + ")"
        guard let expression = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return nil }
        self.expression = expression
        cacheKey = index
    }

    func isSupported(in body: String) -> Bool {
        // Permit wrapped text/table headings, but not a value in a later sentence.
        expression.firstMatch(in: body, range: NSRange(body.startIndex..<body.endIndex, in: body)) != nil
    }
}

enum QuestionIntentRewriteService {
    private nonisolated static let stopwords: Set<String> = [
        "내", "나", "좀", "관련", "정보", "문서", "자료", "내용",
        "알려줘", "찾아줘", "찾기", "검색", "해주세요", "해줘", "줘",
        "어떻게", "하나요", "인가요", "되나요", "있나요", "있어",
        "때", "경우", "하면", "해서", "그리고", "그럼", "혹시",
        "어쩌지", "뭐야", "뭔가요", "궁금해", "얼마야", "얼마나",
        "될", "되는", "됐어", "됐는데", "이면", "라면",
        "the", "a", "an", "is", "of", "for", "to", "from", "how", "what", "my", "please",
        "확인", "싶어", "싶은데", "알고", "같아", "같은데", "하는데", "하려고", "해", "수", "잘", "조금"
    ]

    nonisolated static func rewrite(
        query: String,
        expressionCandidates: [ExpressionCandidate] = [],
        documentIDs: Set<UUID>? = nil
    ) -> QueryRewritePreview {
        let focus = requestFocus(query)
        let normalized = SearchTextNormalizer.normalize(removingFailedStartIdiom(focus.request))
        let rawTokens = normalized.split(separator: " ").map(String.init)
        let surfaces = rawTokens.map(stripParticle).filter { $0.count >= 2 && $0.allSatisfy(\.isASCII) && !stopwords.contains($0) }

        var primaryTerms: [String] = []
        var detectedSignals: [String] = []
        var requiredTerms: [String] = []
        var avoidTerms: [String] = []
        var expandedTerms: [String] = []

        for token in rawTokens {
            for canonical in canonicalTerms(token) where canonical.count >= 2 && !stopwords.contains(canonical) {
                appendUnique(canonical, to: &primaryTerms)
            }
        }

        let phraseText = focus.request.contains("시동") ? SearchTextNormalizer.normalize(focus.request) : normalized
        for (pattern, terms) in phraseRules where phraseText.range(of: pattern, options: .regularExpression) != nil {
            appendAll(terms, to: &primaryTerms)
        }
        for aliases in EvidenceVocabulary.serviceFees where aliases.contains(where: phraseText.contains) {
            appendUnique(aliases[0], to: &primaryTerms)
            appendAll(aliases.dropFirst(), to: &expandedTerms)
        }
        let numericTerms = numericAndUnitTerms(from: rawTokens.map { stripParticle($0) })
        for term in numericTerms {
            appendUnique(term, to: &primaryTerms)
        }

        let hasCharging = containsAny(["충전", "급속", "완속", "충전기", "charging", "charge"], in: primaryTerms)
            || normalized.contains("충전")
        let hasDischarge = containsAny(["방전"], in: primaryTerms)
            || normalized.contains("방전")
        let hasBattery = containsAny(["배터리", "전원", "battery"], in: primaryTerms)
        let hasWheel = containsAny(["바퀴", "타이어", "휠", "공기압", "tpms", "psi", "kpa", "인치", "inch"], in: primaryTerms)
        let hasWarranty = containsAny(["보증", "무상", "warranty"], in: primaryTerms)
        let coverageComponent = ScopedCoverageIntervalEvidence.requestedComponent(in: focus.request)
        let hasFilter = coverageComponent.map { $0 == "filter" }
            ?? containsAny(["필터", "교체", "청소", "filter"], in: primaryTerms)
        if let coverageComponent { appendUnique(coverageComponent, to: &requiredTerms) }
        let hasInstall = containsAny(["설치", "장착", "연결", "주의", "경고"], in: primaryTerms)
        let hasPowerSpecification = containsAny(
            ["정격", "출력", "power", "rated"],
            in: primaryTerms
        )
        let hasDimensionSpecification = containsAny(
            ["폭", "높이", "무게", "width", "height", "weight"],
            in: primaryTerms
        )
        let hasSpecification = hasPowerSpecification || hasDimensionSpecification
        let hasSpeedOrTime = containsAny(["속도", "시간", "주기"], in: primaryTerms)

        var intentLabel = "문서 검색"

        if hasCharging {
            intentLabel = "충전 정보 확인"
            detectedSignals.append("충전 문맥")
            appendAll(["충전", "급속", "완속", "충전기", "charging", "charge", "시간"], to: &expandedTerms)
            appendAll(["충전", "급속", "완속", "charging", "charge"], to: &requiredTerms)

            if hasSpeedOrTime {
                detectedSignals.append("속도/시간 질문")
                appendAll(["타이어", "휠", "공기압", "속도등급"], to: &avoidTerms)
            }
        } else if hasDischarge || (hasBattery && normalized.contains("어쩌")) {
            intentLabel = "문제 해결"
            detectedSignals.append("방전/전원 문제")
            appendAll(["방전", "배터리", "전원", "시동", "battery"], to: &expandedTerms)
            appendAll(["방전", "배터리", "전원", "battery"], to: &requiredTerms)
        } else if hasWheel {
            intentLabel = "스펙 확인"
            detectedSignals.append("타이어/휠 문맥")
            appendAll(["바퀴", "타이어", "휠", "공기압", "tpms", "psi", "kpa", "인치", "wheel", "tire", "tyre"], to: &expandedTerms)
            appendAll(["바퀴", "타이어", "휠", "wheel", "tire", "tyre"], to: &requiredTerms)
        } else if hasWarranty {
            intentLabel = "보증 확인"
            detectedSignals.append("보증/기간 문맥")
            appendAll(["보증", "무상", "기간", "warranty"], to: &expandedTerms)
            appendAll(["보증", "무상", "warranty"], to: &requiredTerms)
        } else if hasFilter {
            intentLabel = "관리 절차"
            detectedSignals.append("교체/관리 문맥")
            appendAll(["필터", "교체", "청소", "주기", "filter"], to: &expandedTerms)
            appendAll(["필터", "교체", "filter"], to: &requiredTerms)
        } else if hasSpecification {
            intentLabel = "스펙 확인"
            detectedSignals.append("수치/규격 문맥")
            if hasPowerSpecification {
                appendAll(["정격", "출력", "power", "rated"], to: &expandedTerms)
            }
            if hasDimensionSpecification {
                appendAll(["폭", "높이", "무게", "width", "height", "weight"], to: &expandedTerms)
            }
        } else if hasInstall {
            intentLabel = "설치 주의"
            detectedSignals.append("설치/주의 문맥")
            appendAll(["설치", "장착", "시공", "연결", "주의", "경고"], to: &expandedTerms)
            appendAll(["설치", "장착", "연결", "주의", "installation", "install"], to: &requiredTerms)
        }

        if numericTerms.isEmpty == false {
            detectedSignals.append("수치/단위")
        }

        for term in primaryTerms {
            appendUnique(term, to: &expandedTerms)
            appendAll(generalSynonyms(for: term), to: &expandedTerms)
        }

        // Candidates carry the normalized form computed at generation time
        // (the same normalizer), and the sort below already trusts it.
        // Re-normalizing every candidate on every question made rewrite
        // cost grow with the whole library (36 candidates per document);
        // only a host row with an empty stored form is normalized here.
        // Canonicalization can translate an English noun. Also match the
        // original spelling so English document expressions remain reachable.
        let candidateKeys = primaryTerms + surfaces.prefix(16)
        let matchingCandidates = expressionCandidates.filter { candidate in
            if let documentIDs {
                guard let id = candidate.documentID, documentIDs.contains(id) else { return false }
            }
            // Generated candidates are at most 24 characters (the token
            // and phrase caps), but a host row can carry an expression
            // or stored form of any length: matching scans it against
            // every primary term on every question, an empty stored
            // form re-normalizes (and reserves capacity for) the whole
            // expression, and a match appends the expression itself to
            // the expanded terms search tests against every chunk.
            // Refuse candidates past 64 characters, deciding from a
            // bounded prefix so the check itself never walks the row.
            guard candidate.expression.prefix(65).count <= 64,
                  candidate.normalizedExpression.prefix(65).count <= 64 else { return false }
            let candidateTerm = candidate.normalizedExpression.isEmpty
                ? SearchTextNormalizer.normalize(candidate.expression)
                : candidate.normalizedExpression
            return candidateTerm.count >= 2 && candidateKeys.contains { candidateTerm.contains($0) || $0.contains(candidateTerm) }
        }.sorted {
            if $0.frequency != $1.frequency { return $0.frequency > $1.frequency }
            if $0.normalizedExpression != $1.normalizedExpression { return $0.normalizedExpression < $1.normalizedExpression }
            return $0.id.uuidString < $1.id.uuidString
        }
        if !matchingCandidates.isEmpty {
            appendUnique("문서 표현 후보", to: &detectedSignals)
        }

        if detectedSignals.isEmpty {
            appendUnique("일반 질문", to: &detectedSignals)
        }
        // Keep late explicit nouns ahead of conversational filler, without
        // dropping the original question or its safety constraints.
        primaryTerms = primaryTerms.filter(isPriorityTerm) + primaryTerms.filter { !isPriorityTerm($0) }
        var prioritizedExpansion: [String] = []
        appendAll(primaryTerms.prefix(16), to: &prioritizedExpansion)
        appendAll(surfaces.prefix(16), to: &prioritizedExpansion)
        appendAll(expandedTerms, to: &prioritizedExpansion)
        // Keep one entry per search key, using the most frequent original
        // spelling in the preview. Both search engines normalize on lookup.
        var spellings: [String: String] = [:]
        for candidate in matchingCandidates.prefix(24) {
            let key = SearchTextNormalizer.normalize(candidate.expression)
            guard !key.isEmpty, spellings[key] == nil else { continue }
            spellings[key] = candidate.expression
            if !prioritizedExpansion.contains(key) { prioritizedExpansion.append(key) }
        }
        prioritizedExpansion = prioritizedExpansion.map { spellings[$0] ?? $0 }
        expandedTerms = prioritizedExpansion
        if !focus.background.isEmpty { appendUnique("배경 시간 표현 분리", to: &detectedSignals) }
        if !focus.excluded.isEmpty { appendUnique("명시적 제외 대상", to: &detectedSignals) }

        let standardTerms = standardQueryTerms(
            primaryTerms: primaryTerms,
            expandedTerms: expandedTerms,
            requiredTerms: requiredTerms
        )
        let normalizedQuery = standardTerms.joined(separator: " ")
        let confidence = confidencePercent(
            primaryTerms: primaryTerms,
            detectedSignals: detectedSignals,
            requiredTerms: requiredTerms,
            numericTerms: numericTerms
        )

        return QueryRewritePreview(
            originalQuery: query,
            normalizedQuery: normalizedQuery.isEmpty ? normalized : normalizedQuery,
            intentLabel: intentLabel,
            primaryTerms: Array(primaryTerms.prefix(16)),
            expandedTerms: Array(expandedTerms.prefix(28)),
            requiredTerms: Array(requiredTerms.prefix(10)),
            avoidTerms: Array(avoidTerms.prefix(8)),
            detectedSignals: Array(detectedSignals.prefix(6)),
            providerLabel: OnDeviceIntelligenceCapability.rewriteProviderLabel,
            confidencePercent: confidence,
            explanation: explanation(
                intentLabel: intentLabel,
                detectedSignals: detectedSignals,
                requiredTerms: requiredTerms
            ),
            requestQuery: focus.request,
            backgroundText: focus.background,
            excludedTerms: focus.excluded,
            attributeTerms: primaryTerms.filter { ["규격", "공기압", "보증금", "주기", "만료일", "출력", "무게", "기간", "용량", "초기화", "세척", "금지", "간격", "속도", "시간", "취소", "급속", "완속"].contains($0) },
            surfaceTerms: Array(surfaces.prefix(16)),
            modelTerms: modelTerms(in: focus.request)
        )
    }

    private nonisolated static let vocabulary = [
        "타이어", "바퀴", "공기압", "규격", "사이즈", "스펙", "압력", "앞바퀴", "뒷바퀴",
        "충전", "급속", "완속", "방전", "배터리", "보증금", "보증", "기간", "만료일", "계약", "임대차",
        "필터", "프리필터", "집진", "세척", "교체", "청소", "주기", "설치", "간격", "와이퍼", "견인",
        "정격", "출력", "용량", "무게", "높이", "속도", "시간", "초기화", "재설정", "네트워크", "와이파이",
        "관리비", "납부", "기한", "반품", "신청", "수령", "예약", "취소", "누수", "조치", "금지", "조건", "주의", "연결"
    ]

    private nonisolated static let phraseRules: [(String, [String])] = [
        (#"시동이?\s*안\s*걸|배터리.{0,8}(죽|나갔)"#, ["방전"]),
        (#"물이?\s*새"#, ["누수"]),
        (#"차.{0,6}끌고\s*가"#, ["견인"]),
        (EvidenceVocabulary.freeRepair, ["보증", "수리", "무상"]),
        (#"언제.{0,8}끝|언제.{0,8}만료"#, ["만료일"]),
        (#"물.{0,8}(씻|담가|담그)"#, ["세척"]),
        (#"다시\s*설정"#, ["초기화"]),
        (#"무거워"#, ["무게"]),
        (#"벽.{0,8}(붙여|띄워)"#, ["설치", "간격"]),
        (#"돌려보내"#, ["반품"]),
        (#"(?:책|도서).{0,24}(?:빌리|빌릴|빌려|대출)|대출.{0,16}책"#, ["도서", "대출"]),
        (#"몇\s*권"#, ["한도"]),
        (#"며칠\s*동안"#, ["기간"]),
        (#"(?:기한|기간|대출).{0,12}늘리|연장할"#, ["연장"]),
        (#"(?:도서관|책|도서).{0,24}돌려(?:주|줘|줄)"#, ["반납", "반납함"]),
        (#"쉬는\s*날"#, ["휴관일"]),
        (#"수업료"#, ["수강료"]),
        (#"재료\s*값"#, ["재료비"]),
        (#"주차\s*요금"#, ["주차비"]),
        (#"예약.{0,10}(?:바꾸|바꿀|바꿔)"#, ["변경"]),
        (#"\bdeposit\b.{0,16}\bback\b"#, ["refund"]),
        (#"언제까지"#, ["마감"]),
        (#"\bcost\b"#, ["fee"]),
        (#"\bcancel\b"#, ["cancellation"]),
        (#"\brefundable\b"#, ["refund"])
    ]

    private nonisolated static func isPriorityTerm(_ term: String) -> Bool {
        vocabulary.contains(term) || term.range(of: #"^[a-z]+[-_]?\d+[a-z]?$"#, options: .regularExpression) != nil
    }

    private nonisolated static func stripParticle(_ token: String) -> String {
        if vocabulary.contains(token) { return token }
        for suffix in ["에서는", "으로", "에서", "까지", "에게", "에는", "은", "는", "이", "가", "을", "를", "의", "도"] where token.hasSuffix(suffix) {
            let stem = String(token.dropLast(suffix.count))
            if stem.count >= 2 { return stem }
        }
        return token
    }

    private nonisolated static func canonicalTerms(_ token: String) -> [String] {
        let stem = stripParticle(token)
        for noun in vocabulary.sorted(by: { $0.count > $1.count }) where stem.hasPrefix(noun) && stem != noun {
            let suffix = String(stem.dropFirst(noun.count))
            if vocabulary.contains(where: suffix.hasPrefix) { return [canonicalTerm(noun)] + canonicalTerms(suffix) }
            // Productive 하다 forms of an existing topic noun are retrieval
            // equivalents (세척할/세척하기 -> 세척), not answer entailment.
            // Match the complete suffix; keep unknown names/compounds intact.
            if suffix.range(of: #"^(?:하(?:다|기|고|면|는|지|도록|면서|려(?:고|면))?|할|한|해(?:서|도|야|요)?|했(?:다|고|던|으면|습니다)?|합(?:니다|니까))$"#,
                            options: .regularExpression) != nil { return [canonicalTerm(noun)] }
        }
        return [canonicalTerm(stem)]
    }

    // "시동이 안 걸려" describes a failed start, not elapsed time.
    // Preserve any separate duration question in the same request.
    nonisolated static func removingFailedStartIdiom(_ text: String) -> String {
        guard text.contains("시동") else { return text }
        return text.replacingOccurrences(
            of: #"시동(?:이|은)?\s*안\s*걸려"#, with: "시동", options: .regularExpression)
    }

    private nonisolated static func requestFocus(_ query: String) -> (request: String, background: [String], excluded: [String]) {
        var request = query
        var background: [String] = []
        var excluded: [String] = []
        // Only a named scene-duration phrase is removed, never an arbitrary
        // earlier clause containing a requested attribute or a negation.
        let backgroundPattern = #"며칠\s*(?:동안\s*)?(?:세워|주차해|보관해)\s*(?:뒀다가|두었다가|뒀는데|두었는데)"#
        let exclusionPattern = #"(?i)(?<![a-z0-9가-힣])(?:[a-z]{1,12}[-_]?\d{1,6}[a-z]?|타이어|바퀴|휠|충전|필터)(?:\s*(?:규격|시간|정보))?(?:은|는|을|를)?\s*(?:말고|제외하고|대신)(?=$|[\s.,!?])"#
        for (pattern, isBackground) in [(backgroundPattern, true), (exclusionPattern, false)] {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            let matches = regex.matches(in: request, range: NSRange(request.startIndex..<request.endIndex, in: request))
            for match in matches.reversed() {
                guard let range = Range(match.range, in: request) else { continue }
                let following = String(request[range.upperBound...].prefix(24))
                if !isBackground && following.range(of: #"^\s*(?:싶지|싶진|싶지는|싶은.{0,8}아니|싶어.{0,8}않|하지\s*않)"#, options: .regularExpression) != nil { continue }
                let value = String(request[range])
                if isBackground { background.insert(value, at: 0) }
                else { excluded.insert(value, at: 0) }
                request.replaceSubrange(range, with: " ")
            }
        }
        return (request.trimmingCharacters(in: .whitespacesAndNewlines), background, excluded)
    }

    private nonisolated static func modelTerms(in text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: #"(?i)(?<![a-z0-9])[a-z]{1,12}[-_]?\d{1,6}[a-z]?(?![a-z0-9])"#) else { return [] }
        return regex.matches(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text)).compactMap {
            Range($0.range, in: text).map { String(text[$0]).lowercased() }
        }
    }

    private nonisolated static func canonicalTerm(_ token: String) -> String {
        let lowercased = token.lowercased()
        if lowercased == "보증금" { return lowercased }
        let aliases = ["size": "규격", "specification": "규격", "사이즈": "규격", "스펙": "규격",
            "pressure": "압력", "바람": "공기압", "front": "앞바퀴", "rear": "뒷바퀴",
            "wiper": "와이퍼", "replacement": "교체", "교채": "교체", "towing": "견인",
            "reset": "초기화", "network": "네트워크", "weight": "무게", "interval": "주기",
            "period": "기간", "time": "시간", "installation": "설치", "clearance": "간격"]
        if let alias = aliases[lowercased] { return alias }

        if lowercased.hasPrefix("방전") {
            return "방전"
        }

        if lowercased.hasPrefix("충전") || lowercased == "charging" || lowercased == "charge" {
            return "충전"
        }

        if lowercased.hasPrefix("배터리") || lowercased == "battery" {
            return "배터리"
        }

        if lowercased.contains("켜지") || lowercased.contains("켜져") || lowercased.contains("꺼졌") || lowercased.contains("꺼져") {
            return "전원"
        }

        if lowercased.hasPrefix("타이어") || lowercased == "tire" || lowercased == "tyre" {
            return "타이어"
        }

        if lowercased.hasPrefix("바퀴") {
            return "바퀴"
        }

        if lowercased.hasPrefix("휠") || lowercased == "wheel" {
            return "휠"
        }

        if lowercased.hasPrefix("공기압") || lowercased == "tpms" || lowercased == "psi" || lowercased == "kpa" {
            return "공기압"
        }

        if lowercased.hasPrefix("보증") || lowercased == "warranty" {
            return "보증"
        }

        if lowercased.hasPrefix("설치") || lowercased.hasPrefix("장착") || lowercased.hasPrefix("시공") {
            return "설치"
        }

        if lowercased.hasPrefix("필터") || lowercased == "filter" {
            return "필터"
        }

        if lowercased.hasPrefix("교체") || lowercased.hasPrefix("갈아") {
            return "교체"
        }

        if lowercased.hasPrefix("청소") {
            return "청소"
        }

        if lowercased.hasPrefix("속도") || lowercased == "speed" || lowercased == "rate" {
            return "속도"
        }

        if lowercased.hasPrefix("시간") || lowercased.hasPrefix("걸려") {
            return "시간"
        }

        if lowercased.hasPrefix("주기") {
            return "주기"
        }

        if lowercased.hasPrefix("출력") || lowercased == "power" {
            return "출력"
        }

        if lowercased.hasPrefix("정격") || lowercased == "rated" {
            return "정격"
        }

        if lowercased.hasPrefix("주의") || lowercased.hasPrefix("조심") {
            return "주의"
        }

        if lowercased.hasPrefix("경고") {
            return "경고"
        }

        if lowercased.hasPrefix("인치") || lowercased == "inch" {
            return "인치"
        }

        return lowercased
    }

    private nonisolated static func numericAndUnitTerms(from rawTokens: [String]) -> [String] {
        var terms: [String] = []
        let knownUnits: Set<String> = [
            "kw", "kwh", "w", "v", "a", "kg", "psi", "kpa", "km", "mm", "cm",
            "inch", "인치", "년", "개월", "시간", "분", "회"
        ]

        for token in rawTokens {
            let compact = token.replacingOccurrences(of: ",", with: ".")

            if compact.contains(where: \.isNumber) {
                appendUnique(compact, to: &terms)

                let isModelIdentifier = compact.range(
                    of: #"^[a-zA-Z가-힣]+\d+$"#,
                    options: .regularExpression
                ) != nil

                if isModelIdentifier == false {
                    let digits = compact.filter { $0.isNumber || $0 == "." }
                    if digits.isEmpty == false {
                        appendUnique(String(digits), to: &terms)
                    }

                    let letters = compact.filter(\.isLetter)
                    let normalizedLetters = String(letters).lowercased()
                    if normalizedLetters.count >= 2 || knownUnits.contains(normalizedLetters) {
                        appendUnique(normalizedLetters, to: &terms)
                    }
                }
            } else if knownUnits.contains(compact.lowercased()) {
                appendUnique(compact.lowercased(), to: &terms)
            }
        }

        return terms
    }

    private nonisolated static func generalSynonyms(for term: String) -> [String] {
        switch term {
        case "바퀴":
            ["타이어", "휠", "wheel", "tire", "tyre", "규격"]
        case "타이어":
            ["바퀴", "휠", "공기압", "tire", "tyre", "규격"]
        case "휠":
            ["바퀴", "타이어", "wheel", "인치"]
        case "공기압":
            ["압력", "psi", "kpa", "tpms"]
        case "충전":
            ["급속", "완속", "충전기", "charging", "charge", "kw", "kwh", "시간"]
        case "방전":
            ["배터리", "전원", "시동", "battery"]
        case "배터리":
            ["방전", "전원", "battery", "충전"]
        case "보증":
            ["무상", "기간", "warranty"]
        case "설치":
            ["장착", "시공", "연결", "주의", "installation", "install"]
        case "필터":
            ["교체", "청소", "filter", "주기"]
        case "속도":
            ["시간", "speed", "rate"]
        case "출력":
            ["정격", "power", "rated"]
        case "정격":
            ["출력", "power", "rated"]
        case "규격":
            ["사이즈", "specification", "size"]
        case "앞바퀴":
            ["앞", "전륜", "front"]
        case "뒷바퀴":
            ["뒤", "후륜", "rear"]
        case "와이퍼":
            ["wiper"]
        case "교체":
            ["replacement", "replace"]
        case "견인":
            ["towing", "tow"]
        case "초기화":
            ["재설정", "reset"]
        case "네트워크":
            ["와이파이", "network", "wifi"]
        case "무게":
            ["중량", "weight", "mass"]
        case "기간":
            ["period", "개월", "months"]
        case "주기":
            ["interval"]
        case "시간":
            ["time", "소요"]
        case "간격":
            ["clearance", "distance"]
        default:
            []
        }
    }

    private nonisolated static func standardQueryTerms(
        primaryTerms: [String],
        expandedTerms: [String],
        requiredTerms: [String]
    ) -> [String] {
        var terms: [String] = []

        appendAll(primaryTerms, to: &terms)
        appendAll(requiredTerms, to: &terms)
        appendAll(Array(expandedTerms.prefix(10)), to: &terms)

        return Array(terms.prefix(14))
    }

    private nonisolated static func confidencePercent(
        primaryTerms: [String],
        detectedSignals: [String],
        requiredTerms: [String],
        numericTerms: [String]
    ) -> Int {
        var score = 36
        score += min(primaryTerms.count * 5, 24)
        score += min(detectedSignals.count * 8, 24)

        if requiredTerms.isEmpty == false {
            score += 12
        }

        if numericTerms.isEmpty == false {
            score += 6
        }

        return min(score, 94)
    }

    private nonisolated static func explanation(
        intentLabel: String,
        detectedSignals: [String],
        requiredTerms: [String]
    ) -> String {
        let signalText = detectedSignals.isEmpty ? "일반 질문" : detectedSignals.joined(separator: ", ")
        let requiredText = requiredTerms.isEmpty ? "필수 문맥 없음" : requiredTerms.prefix(4).joined(separator: ", ")

        return "\(signalText)를 기준으로 `\(intentLabel)` 의도로 정리했습니다. 검색 결과는 \(requiredText) 문맥을 우선 확인합니다."
    }

    private nonisolated static func containsAny(_ needles: [String], in terms: [String]) -> Bool {
        terms.contains { term in
            needles.contains(term)
        }
    }

    private nonisolated static func appendAll<S: Sequence>(_ values: S, to terms: inout [String]) where S.Element == String {
        for value in values {
            appendUnique(value, to: &terms)
        }
    }

    private nonisolated static func appendUnique(_ term: String, to terms: inout [String]) {
        let normalized = SearchTextNormalizer.normalize(term)
        guard normalized.isEmpty == false else {
            return
        }

        guard terms.contains(normalized) == false else {
            return
        }

        terms.append(normalized)
    }
}

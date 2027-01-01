import Foundation

/// Narrow, extractive answers. Retrieve by topic and units before checking
/// conditions. A match elsewhere in the library cannot complete a proof.
struct ScopedPassageEvidence {
    struct Passage {
        let text: String
        let chunks: [DocumentChunk]
    }
    typealias Rule = (String) -> String?
    let model: String?
    let terms: [String]
    let extract: Rule
    private var table: YearColumn?
    private var abstract = false

    private init(_ terms: [String], model: String? = nil, extract: @escaping Rule) {
        self.terms = terms
        self.model = model
        self.extract = extract
    }

    private static func capture(_ pattern: String, _ text: String) -> [String]? {
        AnnotatedPageEvidence.groups(pattern, text)
    }

    private static func quote(_ pattern: String, in text: String) -> String? {
        AnnotatedPageEvidence.soleMatch(pattern, text)?.first
    }

    private static func compact(_ text: String) -> String {
        AnnotatedPageEvidence.compact(text)
    }

    init?(_ query: String) {
        guard query.utf8.count <= 512 else { return nil }
        let q = query.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if let column = YearColumn(q) {
            self.init([column.year]) { _ in nil }
            table = column
        } else if let rule = Self.conditions(q) ?? Self.timing(q) ?? Self.statistics(q) {
            self = rule
        } else { return nil }
    }

    func answer(documents: [UserDocument], scopedID: UUID?, chunks: [DocumentChunk],
                results: inout [DocumentSearchResult]) -> GroundedAnswer? {
        let sources: [DocumentChunk]
        if let model {
            let possible = documents.filter { $0.title.lowercased().contains(model) }
            guard possible.count == 1, let doc = possible.first, doc.title.lowercased() == model,
                  doc.sourceFormat == "PDF", scopedID == nil || scopedID == doc.id else { return nil }
            sources = chunks.filter { $0.documentID == doc.id }
        } else {
            guard scopedID != nil || documents.count == 1 || abstract else { return nil }
            let ids = Set(documents.filter {
                $0.sourceFormat == "PDF" && (scopedID == nil || scopedID == $0.id)
            }.map(\.id))
            sources = chunks.filter { ids.contains($0.documentID) }
        }
        guard !sources.isEmpty, sources.count <= 2400,
              sources.allSatisfy({ $0.body.utf8.count <= 8192 && $0.pageNumber > 0 }) else { return nil }

        let candidates: [DocumentChunk]
        if let table {
            candidates = table.rows(in: sources)
        } else {
            candidates = sources.filter { chunk in
                let body = Self.compact(chunk.body)
                return terms.allSatisfy { body.contains($0) }
            }
        }
        guard !candidates.isEmpty, candidates.count <= 32 else { return nil }
        // Keep retrieval and proof separate. Rank actual matching passages,
        // even when the requested edition or exception fails validation.
        let matches = Set(candidates.map(\.id))
        let previous = results.filter { matches.contains($0.chunk.id) }
        let known = Set(previous.map(\.chunk.id))
        let extras = candidates.filter { !known.contains($0.id) }.sorted {
            ($0.documentTitle, $0.pageNumber, $0.ordinal) < ($1.documentTitle, $1.pageNumber, $1.ordinal)
        }
        let newHits = extras.map {
            DocumentSearchResult(chunk: $0, score: 0, matchedTerms: [], sourceLabel: "Passage search")
        }
        results = Array((previous + newHits + results.filter { !matches.contains($0.chunk.id) }).prefix(5))
        let proof: Passage
        if let table {
            guard let bound = table.bind(candidates, sources: sources) else { return nil }
            proof = bound
        } else {
            guard Set(candidates.map(\.documentID)).count == 1 else { return nil }
            let quotes = candidates.compactMap { chunk -> Passage? in
                let text = chunk.body.split(whereSeparator: \.isWhitespace).joined(separator: " ")
                guard let sentence = extract(text) else { return nil }
                return Passage(text: sentence, chunks: [chunk])
            }
            guard quotes.count == 1, let only = quotes.first else { return nil }
            guard let chunk = only.chunks.first else { return nil }
            // A following sentence can narrow a seemingly unconditional claim.
            // Check across a chunk break, without borrowing an answer there.
            let next = sources.first { $0.documentID == chunk.documentID && $0.ordinal == chunk.ordinal + 1 }
            let continuation = String(next?.body.prefix(while: { !".!?".contains($0) }) ?? "")
            let context = (chunk.body + " " + continuation).split(whereSeparator: \.isWhitespace).joined(separator: " ")
            guard context.range(of: #"(?:^|[.!?] )(?:(?:except|unless|however|but|only if|this does not apply)\b|다만|단,|하지만|그러나|예외)"#,
                                options: [.regularExpression, .caseInsensitive]) == nil else { return nil }
            proof = only
        }
        let ranked = Set(results.map(\.chunk.id))
        results += proof.chunks.filter { !ranked.contains($0.id) }.map {
            DocumentSearchResult(chunk: $0, score: 0, matchedTerms: [], sourceLabel: "PDF page evidence")
        }
        let citations = proof.chunks.map {
            EvidenceSnippet(title: $0.title, body: $0.body, citation: $0.citation, sourceChunkID: $0.id)
        }
        return GroundedAnswer(state: .grounded, title: "원문 확인", summary: proof.text,
            highlights: [], snippets: citations, confidenceLabel: "원문 확인", sourceCount: citations.count,
            footerNote: "인용된 원문의 조건과 적용 범위를 확인하세요.")
    }
}

private extension ScopedPassageEvidence {
    // Bind a first count column only. Packed multi-year lines, supplementary
    // breakdowns and edition markers from a different report are ineligible.
    struct YearColumn {
        let year: String
        let measure: String
        let label: String
        let companion: String
        let provisional: Bool

        init?(_ q: String) {
            let pattern = #"^([가-힣 ]{2,20}수)(?:와|과) ([가-힣 ]{2,20})(?:을|를) (?:같이 |함께 )?(?:실은 |담은 )?(?:통계)?표(?:의|를 보면|에서|에 따르면) (\d{4})년 (잠정|확정) ([가-힣 ]{2,20}수)(?:는|가) (?:정확히 )?몇 명(?:이야|인가요|이었어|이었나요)\??$"#
            guard let m = capture(pattern, q), compact(m[1]) == compact(m[5]) else { return nil }
            year = m[3]
            measure = compact(m[1])
            label = m[1]
            companion = compact(m[2])
            provisional = m[4] == "잠정"
        }

        func rows(in chunks: [DocumentChunk]) -> [DocumentChunk] {
            let headings = Set(chunks.filter {
                let text = compact($0.body)
                return text.contains("연도" + measure) && text.contains(companion)
            }.map(\.pageNumber))
            return chunks.filter { chunk in
                headings.contains(chunk.pageNumber) && chunk.body.components(separatedBy: .newlines).contains {
                    $0.hasPrefix(year + " ") || $0.hasPrefix(year + "p ")
                }
            }
        }

        func bind(_ candidates: [DocumentChunk], sources: [DocumentChunk]) -> Passage? {
            guard candidates.count == 1, let row = candidates.first else { return nil }
            let front = compact(sources.filter { $0.pageNumber <= 4 }.map(\.body).joined())
            guard front.contains(year) else { return nil }
            let preliminary = front.contains("잠정결과임") || front.contains("잠정치로서")
            let final = front.contains("확정치로서") || front.contains("확정결과임")
            guard preliminary != final, provisional == preliminary else { return nil }
            let page = sources.filter { $0.pageNumber == row.pageNumber }.sorted { $0.ordinal < $1.ordinal }
            let headings = page.filter { compact($0.body).contains("연도" + measure) }
            guard headings.count == 1, let header = headings.first, header.ordinal <= row.ordinal,
                  compact(header.body).contains("단위:명,"), compact(header.body).contains(companion),
                  let label = header.body.components(separatedBy: .newlines).first(where: { compact($0).hasPrefix("연도" + measure) }),
                  compact(label).hasSuffix(companion), page.count <= 8,
                  zip(page, page.dropFirst()).allSatisfy({ $0.ordinal + 1 == $1.ordinal }) else { return nil }
            let marker = year + (provisional ? "p" : "")
            let lines = page.flatMap { $0.body.components(separatedBy: .newlines) }
            // Never bind a row after another table, a repeated header or a
            // qualification that changes the meaning of the first column.
            guard lines.filter({ compact($0).hasPrefix("연도") }).count == 1,
                  lines.filter({ compact($0).contains("단위:") }).count == 1,
                  !lines.contains(where: { $0.hasPrefix("*") || $0.hasPrefix("주:") || $0.hasPrefix("※") })
            else { return nil }
            let records = lines.filter { $0.hasPrefix(year + " ") || $0.hasPrefix(year + "p ") }
            guard records.count == 1, let record = records.first,
                  let m = capture("^" + marker + #"\s+(\d{1,3}(?:,\d{3})+)(?:\s+-?(?:\d{1,3}(?:,\d{3})+|\d+)(?:\.\d+)?){1,12}$"#, record)
            else { return nil }
            let edition = provisional ? "잠정" : "확정"
            return Passage(text: marker + " · " + edition + " " + self.label + " " + m[1] + "명",
                           chunks: header.id == row.id ? [row] : [header, row])
        }
    }

    static func conditions(_ q: String) -> Self? {
        // Require the same action, object, event and order in the condition.
        if let m = capture(#"^what (?:happens|will happen) (?:if|when) (?:i|we|you) (raise|open|close|press) the ([a-z-]+) (after|before) the ([a-z-]+) (?:has )?(started|stopped)\??$"#, q) {
            guard let action = ["raise":"raised", "open":"opened", "close":"closed", "press":"pressed"][m[1]]
            else { return nil }
            let condition = "if the \(m[2]) is \(action) \(m[3]) the \(m[4]) (?:has )?\(m[5])"
            return Self([m[2], action, m[4], m[5], m[3]]) { text in
                quote(#"(?:^|(?<=[.!?] ))[A-Z][^.!?;]{1,90} "# + condition + #"\."#, in: text)
            }
        }
        if let m = capture(#"^([가-힣 ]{2,18})(?:가|이) (시작|종료)된 (뒤|후|전)(?:에)? ([가-힣]{2,14})(?:를|을) (올리|내리|누르)면 (?:어떻게 돼|무슨 일이 생겨|어떻게 되나요)\??$"#, q) {
            let event = compact(m[1])
            let time = m[3] == "전" ? "전" : "(?:후|뒤)"
            let condition = event.map(String.init).joined(separator: #"\s*"#) + "(?:가|이) " + m[2] +
                "된 " + time + "(?:에)? " + m[4] + "(?:를|을) " + m[5] + "면 "
            return Self([event, m[4], m[5] + "면"]) { text in
                quote(#"(?:^|(?<=\. ))"# + condition + #"[^.;]{2,64}\."#, in: text)
            }
        }
        if let m = capture(#"^(?:when|under what conditions) (?:does|would) ([a-z-]+) (?:count|qualify) as (?:a |an )?([a-z -]{3,40})\??$"#, q) {
            let pattern = #"(?:^|(?<=\. ))"# + m[1] + #" (?:is|was) not (?:reported|counted|classified) as (?:a |an )?"# +
                m[2] + #" unless [^.;]{2,180}\."#
            return Self([m[1], compact(m[2]), "unless"]) { quote(pattern, in: $0) }
        }
        if let m = capture(#"^can the ([a-z-]+) fail to (start|stop) if the ([a-z-]+) (?:can't|cannot) ([a-z-]+)\??$"#, q) {
            let noun = m[1].hasPrefix("self-") ? String(m[1].dropFirst(5)) : m[1]
            let pattern = #"(?:^|(?<=\. ))(?:note that )?the (?:self-)?"# + noun + " may not " + m[2] +
                #"[^.;]{0,80} if the "# + m[3] + " is unable to " + m[4] + #"\b[^.;]{0,100}\."#
            return Self([m[1], m[3], m[4]]) { quote(pattern, in: $0) }
        }
        return nil
    }

    static func timing(_ q: String) -> Self? {
        // One shot is not an interval. Never substitute the first delay.
        if let m = capture(#"^([가-힣 ]{2,16})(?:로|으로) (?:여러 장|두 장 이상) (?:찍을|촬영할) 때 (?:사진|촬영|컷)(?: 사이)? 간격(?:은|이) (?:얼마나 돼|몇 초야|얼마인가요)\??$"#, q) {
            return Self([compact(m[1]), "간격", "촬영"]) { text in
                quote(#"1 (?:이외의 값을 선\s*택할 경우|보다 큰 값을 선택하면) (?:약 )?\d+(?:\.\d+)?초 간격으로 촬영(?:됩니다|합니다)(?=[.)])"#, in: text)?
                    .replacingOccurrences(of: "선 택", with: "선택")
            }
        }
        if let m = capture(#"^how far apart are (?:shots|pictures) if i set the ([a-z-]+) to take more than one (?:picture|shot)\??$"#, q) {
            return Self([m[1], "shots", "intervals"]) { text in
                quote(#"(?:if|when) (?:a value other than 1|more than one shot) is selected, shots (?:will be|are) taken at intervals of (?:about )?\d+(?:\.\d+)? seconds(?=[.)])"#, in: text)
            }
        }
        if let m = capture(#"^([a-z]{1,6}\d{2,6}) (?:셀프 )?타이머를 시작하면 몇 초 (?:뒤|후)에 ([가-힣]+)(?:가|이) (?:열려|작동해|릴리즈돼)\??$"#, q) {
            return Self(["타이머가시작된뒤", "초후에" + m[2]], model: m[1]) { text in
                quote(#"(?:^|(?<=\. ))타이머가 시작된 뒤 (?:약 )?\d+초 후에 "# + m[2] + #"\s*(?:가|이) (?:릴리즈|작동)됩니다\."#, in: text)?
                    .replacingOccurrences(of: m[2] + " 가", with: m[2] + "가")
            }
        }
        if let m = capture(#"^how long after the ([a-z-]+) starts does the ([a-z]{1,6}\d{2,6}) (release|open|close) the ([a-z-]+)\??$"#, q) {
            let action = m[3] == "open" ? "opened" : m[3] + "d"
            return Self([m[1] + "starts", m[4], action, "secondsafter"], model: m[2]) { text in
                quote(#"(?:^|(?<=\. ))the "# + m[4] + " will be " + action +
                    #" [a-z0-9 -]{1,24} seconds after the "# + m[1] + #" starts\."#, in: text)
            }
        }
        if let m = capture(#"^([가-힣]+) 직전 ([가-힣]+)(?:은|는) 언제부터 더 (빨라|느려)져\??$"#, q) {
            return Self([m[1], m[2], m[3], "초전"]) { text in
                quote(m[1] + #"하기 \d+초 전에 [^.;]{0,70}"# + m[2] + "(?:이|가) 더 " + m[3] + #"집니다\."#, in: text)
            }
        }
        return nil
    }

    static func statistics(_ q: String) -> Self? {
        if let m = capture(#"^(\d{4})년 ([가-힣]+) 통계(?:를 확정할 때| 확정치에) 언제까지 몇 개월(?:간| 동안)의 신고를 (?:반영|포함|집계)했(?:어|나요)\??$"#, q) {
            return Self([m[1], m[2], "개월간", "신고", "확정치"]) { text in
                quote(m[1] + #"년에 발생한 "# + m[2] + #" [^.]{1,40}\d{4}년 \d{1,2}월까지\s*\(\d+개월간\) 신고된 [^.]{1,50}결과임"#, in: text)
            }
        }
        if let m = capture(#"^(\d{4})년 잠정 (?:집계|통계)는 언제까지 (?:신고한 자료를 썼고|접수했고) (?:늦게 들어올 신고|지연 신고)는 어떻게 (?:처리|반영)했(?:어|나요)\??$"#, q) {
            return Self([m[1], "잠정결과", "지연신고", "추정"]) { text in
                quote(m[1] + #"년에 발생한 [^.]{1,70}\d{4}년 \d{1,2}월\s*까지의 신고분 [^.]{1,90}지연 신고분을 추정[^.]{1,40}결과임"#, in: text)?
                    .replacingOccurrences(of: "월 까지", with: "월까지")
            }
        }
        if let m = capture(#"^(?:in the abstract|according to the abstract), how much ([a-z]+) did (?:the )?([a-z ]{2,36}) use per day in (\d{4}) and how did that compare (?:with|to) (\d{4})\??$"#, q) {
            let pattern = #"(?<=abstract )"# + m[1] + #" use in (?:the )?"# + m[2] + " in " + m[3] +
                #" was (?:estimated to be )?(?:about )?[\d,.]+ [a-z ]{2,36} per day[^.]{0,60}[\d.]+ percent (?:less|greater|more) than in "# + m[4] + #"\."#
            var rule = Self(["abstract", m[1], compact(m[2]), m[3], m[4], "perday"]) { quote(pattern, in: $0) }
            rule.abstract = true
            return rule
        }
        return nil
    }
}

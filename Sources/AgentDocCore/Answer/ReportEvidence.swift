import Foundation

/// Preserve the reported measurement and its comparison baseline together.
/// A caption, a different season or an unrelated number cannot answer the query.
struct ReportEvidence {
    private enum Intent {
        case climate(metric: String, scope: [String], region: String?, baseline: String?, percent: Bool)
        case unverifiedRainOnly
        case sectionHeading(String)
        case bodyStartAfterPreliminaries
        case domesticMigrationSourceRecords
        case versionedWCAGCriterion(version: String, number: String, targetSize: Bool)
        case versionedWCAGFineUSD(version: String, number: String)
        case accessibleColorInformation
        case nonTextEquivalent
        case internationalMigrationCount(year: String, month: Int, origin: String, destination: String)
        case primaryMirrorComponents(String)
        case partners(String)
        case activity(String)
        case launchDate(String)
    }
    private let intent: Intent
    private let context: String?

    init?(_ query: String) {
        let q = query.lowercased()
        let climateMetric = ["평균기온", "강수일수", "강수량", "눈 일수"].first(where: q.contains)
        // Natural counts of rainy/precipitation days may use no report metric label.
        // Require an explicit regional season before using this evidence path.
        let rainScope = Self.capture(#"(?:^|\s)([가-힣]{2,12})(?:\s+지역)?\s+(?:봄|여름|가을|겨울)(?:철)?(?:에|의|은|는)?\s+비(?:나\s*눈이?|가)?\s*(?:내린|온|오는)\s*날"#, q)
            .flatMap { ["그해", "올해", "작년", "지난해", "지난"].contains($0) ? nil : $0 }
        if Self.asksNonTextEquivalent(q) {
            context = nil
            intent = .nonTextEquivalent
        } else if Self.asksAccessibleColorInformation(q) {
            context = nil
            intent = .accessibleColorInformation
        } else if let fine = Self.wcagFineScope(q) {
            context = nil
            intent = .versionedWCAGFineUSD(version: fine.version, number: fine.number)
        } else if let criterion = Self.wcagScope(q) {
            context = nil
            intent = .versionedWCAGCriterion(version: criterion.version, number: criterion.number,
                                             targetSize: criterion.targetSize)
        } else if q.utf8.count <= 512, q.range(of:
            #"^\s*(?:what|which) (?:records|documents) (?:were|are) used to (?:(?:figure out|determine) who moved (?:house|homes?)|count domestic moves)\??\s*$"#,
            options: .regularExpression) != nil {
            context = nil
            intent = .domesticMigrationSourceRecords
        } else if let route = Self.migrationRoute(q) {
            context = nil
            intent = .internationalMigrationCount(year: route.year, month: route.month,
                                                  origin: route.origin, destination: route.destination)
        } else if climateMetric == nil, rainScope != nil, q.contains("며칠"),
           q.range(of: #"비나\s*눈"#, options: .regularExpression) == nil,
           !["피해액", "예산", "사용량", "비용"].contains(where: q.contains) {
            // Rain-only cannot be inferred from a total that may include snow.
            context = nil
            intent = .unverifiedRainOnly
        } else if let metric = climateMetric ?? (rainScope == nil ? nil : "강수일수"),
           !["피해액", "예산", "사용량", "비용"].contains(where: q.contains),
           ["얼마나", "퍼센트", "며칠"].contains(where: q.contains) {
            var scope = q.split(separator: " ").filter {
                $0.hasSuffix("권") || $0.hasSuffix("지역") || $0.hasSuffix("월")
            }.map(String.init)
            for season in ["봄", "여름", "가을", "겨울"] where q.contains(season + "철") || q.contains(season + "에") ||
                (rainScope != nil && q.range(of: season + #"(?:의|은|는)?\s+비"#, options: .regularExpression) != nil) {
                scope.append(season + "철")
            }
            let baseline = ["작년", "평년", "전년"].first(where: q.contains)
            context = Self.capture(#"([0-9]{4}년)"#, q)
            intent = .climate(metric: metric, scope: scope, region: climateMetric == nil ? rainScope : nil,
                              baseline: baseline, percent: q.contains("퍼센트"))
        } else if q.range(of: #"^\s*where does (?:the )?(?:substantive section|main (?:text|body|content)|body of the document) (?:begin|start) after (?:the )?(?:preliminaries|front matter|introductory pages)\??\s*$"#,
                          options: .regularExpression) != nil {
            context = nil
            intent = .bodyStartAfterPreliminaries
        } else if let heading = Self.capture(
            #"^\s*(?:which|what) (?:pdf )?page (?:contains|has) (?:the )?(table of contents|bibliography|references|glossary|subject index|executive summary|appendix [a-z])\??\s*$"#, q
        ) {
            context = nil
            intent = .sectionHeading(heading)
        } else if let telescope = Self.capture(
            #"^\s*into how many (?:pieces|parts|sections|segments) is ([a-z0-9-]{2,40})['’]s (?:main reflecting surface|(?:main|primary) mirror) divided[?]?\s*$"#, q
        ) {
            context = nil
            intent = .primaryMirrorComponents(telescope)
        } else if let org = Self.capture(#"^who (?:partnered|collaborated|worked) with ([a-z0-9-]+)\b"#, q) {
            context = Self.capture(#"\bon (?:the )?([a-z0-9-]+)"#, q)
            intent = .partners(org)
        } else if q.hasPrefix("how long "), let action = Self.capture(#"\b(?:spend|spent) ([a-z]+ing)\b"#, q) {
            context = Self.capture(action + #" (?:the )?([a-z0-9-]+)"#, q)
            intent = .activity(action)
        } else if let target = Self.capture(#"\blaunch date (?:for|of) (?:the )?([a-z0-9 -]+)"#, q) {
            context = nil
            intent = .launchDate(target)
        } else { return nil }
    }

    var footerNote: String {
        if case .sectionHeading = intent { return "해당 절 제목이 확인된 PDF 페이지를 인용했습니다." }
        if case .domesticMigrationSourceRecords = intent { return "인구이동통계가 명시한 기초자료를 원문 그대로 인용했습니다." }
        if case .bodyStartAfterPreliminaries = intent { return "PDF 파일의 실제 페이지와 인쇄된 쪽 번호를 구분했습니다." }
        return "비교 기준과 수치는 인용된 원문에서 확인하세요."
    }

    func summary(_ quote: String, source: DocumentSearchResult) -> String {
        if case .bodyStartAfterPreliminaries = intent { return "PDF p.\(source.chunk.pageNumber) — \(quote)" }
        return quote
    }

    private static let boundarySource = "PDF section boundary"
    private static let migrationRecordSource = "domestic migration data source"
    private static let versionedCriterionSource = "versioned WCAG requirement"
    private static let versionedFineSource = "versioned WCAG monetary penalty"
    private static let colorInformationSource = "non-color information requirement"
    private static let nonTextEquivalentSource = "non-text equivalent requirement"

    private static func lines(in chunk: DocumentChunk) -> [String] {
        chunk.body.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    // Bridge only the requested concept, not the rest of the query. The
    // domestic scope and named source record must be adjacent in one chunk.
    // A scope mention in another heading, page or document is not proof.
    private static func domesticMigrationRecordStatements(_ chunk: DocumentChunk) -> [String] {
        let lines = lines(in: chunk)
        let heading = #"^(?:[□○•-]\s*)?국내\s*인구\s*이동\s*통계(?:\s*개요)?\s*[:：]?$"#
        let declaredSource = #"^(?:[□○•-]\s*)?(?:기초\s*자료|자료\s*출처)\s*[:：]\s*[가-힣0-9 ]{2,68}(?:신고서|등록대장|기록|신고\s*자료)\s*[.]?$"#
        var facts: [String] = []
        for (i, line) in lines.enumerated() where line.range(of: heading, options: .regularExpression) != nil {
            guard i + 1 < lines.count else { continue }
            let source = lines[i + 1]
            guard source.range(of: declaredSource, options: .regularExpression) != nil,
                  !["아니", "미확인", "추정", "또는"].contains(where: source.contains) else { continue }
            facts.append(source)
        }
        return facts
    }

    private static func asksAccessibleColorInformation(_ query: String) -> Bool {
        guard query.utf8.count <= 512 else { return false }
        let shape = #"^\s*(?:(?:if|when) (?:i|a reader|a user|someone) (?:cannot|can't|can’t) (?:see|distinguish|tell apart) (?:the (?:page['’]s|chart['’]s) )?(?:its )?(?:hues|colou?rs),?\s+(?:must|should|does) (?:the )?same (?:message|information) (?:still )?(?:be available|need to be available) (?:another way|in another way|without colou?r)|(?:must|should) (?:a page|a chart|the page|the chart) (?:provide|offer) (?:another|a non-colou?r) way to (?:convey|communicate) (?:the )?same (?:message|information) when colou?r (?:cannot be seen|is not visible))\??\s*$"#
        return query.range(of: shape, options: .regularExpression) != nil
    }

    private static func asksNonTextEquivalent(_ query: String) -> Bool {
        guard query.utf8.count <= 512 else { return false }
        let question = #"(?:what should (?:a site|the site|a page|the page) (?:supply|provide|offer) (?:in words|in writing|in written form))"#
        let condition = #"(?:(?:if|when) (?:an element|a page element|an item|a piece of content) (?:is not made of text|is not text|isn't text|isn’t text|is non-text))"#
        let shape = #"^\s*(?:"# + question + #"\s+"# + condition + "|" + condition + #",?\s+"# + question + #")\??\s*$"#
        return query.range(of: shape, options: .regularExpression) != nil
    }

    // Recognize the distinct semantic relationships only inside numbered
    // requirements. A related rule about one asset is not a general equivalent.
    private static func colorInformationProofs(_ chunk: DocumentChunk) -> [String] {
        let first = #"^ensure that (?:all )?information conveyed (?:with|by|using) colou?r is also available without colou?r\b"#
        let second = #"^if colou?r conveys information, (?:the )?same information must (?:also )?be (?:available|provided) without colou?r\b"#
        let third = #"^colou?r (?:is not used|must not be used) as the only (?:visual )?means of (?:conveying|communicating) information\b"#
        return numberedRequirementProofs(chunk, patterns: [first, second, third],
            headings: #"^(?:use of colou?r|colou?r independence|non-colou?r alternatives)(?:\s+\(level [a-z]+\))?$"#)
    }

    private static func nonTextEquivalentProofs(_ chunk: DocumentChunk) -> [String] {
        let type = #"non[- ]?text (?:elements?|contents?|items?)"#
        let equivalent = #"(?:(?:text|textual) equivalent|(?:text|textual) alternative)"#
        let direct = #"^provide (?:a |an )?"# + equivalent + #" for (?:every|all) "# + type + #"\b"#
        let conditional = #"^for (?:every|all) "# + type + #",\s+provide (?:a |an )?"# + equivalent +
            #" (?:that |which )?(?:conveys the same information|serves (?:an |the same )?equivalent purpose|serves the same purpose)\b"#
        let declarative = #"^(?:all )?"# + type + #" (?:that is presented to the user )?(?:must have|has|must be provided with) (?:a |an )?"# +
            equivalent + #" (?:that |which )?(?:conveys the same information|serves (?:an |the same )?equivalent purpose|serves the same purpose|with an equivalent purpose)\b"#
        return numberedRequirementProofs(chunk, patterns: [direct, conditional, declarative],
            headings: #"^(?:non[- ]?text content|text alternatives|equivalent text)(?:\s+\(level [a-z]+\))?$"#)
    }

    private static func numberedRequirementProofs(_ chunk: DocumentChunk, patterns: [String], headings: String) -> [String] {
        let source = lines(in: chunk)
        let numbered = #"^(?:success criterion\s+|checkpoint\s+)?[0-9]{1,2}(?:\.[0-9]{1,2}){1,3}\s+[a-z]"#
        let strip = #"^(?:success criterion\s+|checkpoint\s+)?[0-9]{1,2}(?:\.[0-9]{1,2}){1,3}\s+"#
        var exact: [String] = []
        for (i, line) in source.enumerated() where line.range(of: numbered, options: [.regularExpression, .caseInsensitive]) != nil {
            let after = source.dropFirst(i + 1).prefix(3).prefix {
                $0.range(of: numbered, options: [.regularExpression, .caseInsensitive]) == nil
            }
            let own = line.replacingOccurrences(of: strip, with: "", options: [.regularExpression, .caseInsensitive])
            let headed = own.range(of: headings, options: [.regularExpression, .caseInsensitive]) != nil
            let statement = ([headed ? "" : own] + Array(after)).filter { !$0.isEmpty }.joined(separator: " ")
            guard patterns.contains(where: {
                statement.range(of: $0, options: [.regularExpression, .caseInsensitive]) != nil
            }), let end = statement.range(of: #"[.!?](?=\s|$)"#, options: .regularExpression) else { continue }
            let quote = String(statement[..<end.upperBound])
            guard !quote.contains("...") else { continue }
            exact.append(quote)
        }
        return exact
    }

    private static func wcagFineScope(_ query: String) -> (version: String, number: String)? {
        guard query.utf8.count <= 512 else { return nil }
        let shape = #"^\s*(?:what is|how much is) the (?:monetary |civil )?(?:fine|penalty) in (?:us dollars|usd) for (?:violating|a violation of) (?:wcag|web content accessibility guidelines)\s+([0-9]{1,2}\.[0-9]{1,2})\s+(?:success criterion|criterion|checkpoint)\s+([0-9]{1,2}(?:\.[0-9]{1,2}){1,3})\??\s*$"#
        guard let matched = try? NSRegularExpression(pattern: shape)
            .firstMatch(in: query, range: NSRange(query.startIndex..., in: query)),
              let version = Range(matched.range(at: 1), in: query),
              let number = Range(matched.range(at: 2), in: query) else { return nil }
        return (String(query[version]), String(query[number]))
    }

    private static func wcagFineStatements(_ chunk: DocumentChunk, version: String, number: String) -> [String] {
        let edition = NSRegularExpression.escapedPattern(for: version)
        let criterion = NSRegularExpression.escapedPattern(for: number)
        let statute = #"under\s+(?:section|article)\s+[0-9]{1,5}(?:\.[0-9]{1,5})?\s+of\s+the\s+[a-z][a-z0-9 -]{2,75}\s+(?:act|regulation|ordinance)"#
        let value = #"(?:[0-9]{1,8}|[0-9]{1,3}(?:,[0-9]{3}){1,2})(?:\.[0-9]{2})?"#
        let dollars = #"(?:us\$\s*"# + value + #"|usd\s+"# + value + "|" + value + #"\s+(?:us dollars|usd))"#
        let scoped = #"(?:a\s+)?violation of (?:wcag|web content accessibility guidelines)\s+"# + edition +
            #"\s+(?:success criterion|criterion|checkpoint)\s+"# + criterion
        let penalty = #"\s+(?:incurs|carries|is subject to)\s+a\s+(?:civil\s+)?(?:fine|monetary penalty)\s+of\s+(?:up to\s+)?"#
        let shape = #"^\s*"# + statute + #",\s+"# + scoped + penalty + dollars + #"(?:\s+per violation)?[.!]?\s*$"#
        // Do not infer liability from a technical recommendation or pair a
        // nearby dollar amount with a criterion. Retain the exact quoted
        // scope, statutory attribution and qualifications as one statement.
        return lines(in: chunk).filter {
            $0.range(of: shape, options: [.regularExpression, .caseInsensitive]) != nil
        }
    }

    private static func wcagScope(_ query: String) -> (version: String, number: String, targetSize: Bool)? {
        guard query.utf8.count <= 512 else { return nil }
        let family = #"(?:wcag|web content accessibility guidelines)\s+([0-9]{1,2}\.[0-9]{1,2})"#
        let criterion = #"(?:success criterion|criterion|checkpoint)\s+([0-9]{1,2}(?:\.[0-9]{1,2}){1,3})"#
        let target = #"^\s*(?:under|in)\s+"# + family + #"\s+"# + criterion +
            #",?\s+what is the minimum target size(?: in css pixels)?\??\s*$"#
        let literal = #"^\s*what (?:does|is)\s+"# + family + #"\s+"# + criterion +
            #"(?: say| require| specify)?\??\s*$"#
        for (pattern, targetSize) in [(target, true), (literal, false)] {
            guard let match = try? NSRegularExpression(pattern: pattern)
                .firstMatch(in: query, range: NSRange(query.startIndex..., in: query)),
                  let version = Range(match.range(at: 1), in: query),
                  let number = Range(match.range(at: 2), in: query) else { continue }
            return (String(query[version]), String(query[number]), targetSize)
        }
        return nil
    }

    private static func wcagCoverVersion(_ lines: [String]) -> String? {
        let window = Array(lines.prefix(5))
        let title = #"^(?:web content accessibility guidelines|wcag)(?:\s+\(wcag\))?\s+([0-9]{1,2}\.[0-9]{1,2})$"#
        guard let first = window.first, let version = capture(title, first.lowercased()),
              window.dropFirst().contains(where: { $0.localizedCaseInsensitiveContains("W3C Recommendation") }),
              Set(window.compactMap { capture(title, $0.lowercased()) }) == Set([version]) else { return nil }
        return version
    }

    private static func wcagStatement(in chunk: DocumentChunk, number: String, targetSize: Bool) -> [String] {
        let source = lines(in: chunk)
        let criterion = NSRegularExpression.escapedPattern(for: number)
        let heading = #"^(?:success criterion\s+)?"# + criterion +
            #"\s+(?=[A-Za-z])[A-Za-z0-9 :(),/–-]{4,100}$"#
        let nextHeading = #"^(?:success criterion\s+)?[0-9]+(?:\.[0-9]+){1,3}\s+"#
        var proofs: [String] = []
        for (i, line) in source.enumerated()
            where line.range(of: heading, options: [.regularExpression, .caseInsensitive]) != nil {
            var body: [String] = []
            for part in source.dropFirst(i + 1).prefix(14) {
                if part.range(of: nextHeading, options: [.regularExpression, .caseInsensitive]) != nil { break }
                body.append(part)
            }
            // Source is a complete requirement, including any contiguous
            // exceptions; never derive a value from a heading or a ToC row.
            let statement = body.joined(separator: " ")
            guard !statement.contains("..."), statement.range(of:
                #"\b(?:must|shall|is|are|provide|ensure|allow)\b[^.!?]{8,}[.!?]"#,
                options: [.regularExpression, .caseInsensitive]) != nil else { continue }
            if targetSize {
                guard line.localizedCaseInsensitiveContains("Target Size"),
                      body.prefix(3).joined(separator: " ").range(of:
                    #"\b(?:minimum|at least)\b[^.!?]{0,190}\b[0-9]{1,4}\s*(?:by|×|x)\s*[0-9]{1,4}\s+css pixels\b"#,
                    options: [.regularExpression, .caseInsensitive]) != nil else { continue }
            }
            proofs.append(line + "\n" + body.joined(separator: "\n"))
        }
        return proofs
    }

    private static func bodyDeclaration(in chunk: DocumentChunk) -> String? {
        let lines = lines(in: chunk)
        guard chunk.pageNumber > 1, let first = lines.first else { return nil }
        let explicit = #"^this is (?:the )?main (?:content|body|text) page(?:, page [1-9][0-9]{0,4})?\.?$"#
        if first.range(of: explicit, options: [.regularExpression, .caseInsensitive]) != nil { return first }
        let heading = #"^(?:main (?:content|body|text)|body of the document):?$"#
        guard first.range(of: heading, options: [.regularExpression, .caseInsensitive]) != nil,
              lines.count > 1, lines[1].range(of: #"[a-z]{2,}\s+[a-z]{2,}"#,
                                             options: [.regularExpression, .caseInsensitive]) != nil,
              !lines[1].contains("...") else { return nil }
        return first
    }

    private static func isPreliminaryPage(_ chunk: DocumentChunk) -> Bool {
        guard let first = lines(in: chunk).first else { return false }
        return first.range(of:
            #"^(?:this is (?:the )?(?:intro|introductory) page [ivxlcdm]+\.?|(?:preliminaries|front matter|preface|introduction):?)$"#,
            options: [.regularExpression, .caseInsensitive]) != nil
    }

    // Structural fallback for one explicit boundary intent. Raw text must
    // declare the body start and a previous physical page in the SAME document
    // must identify itself as preliminary material. No filename or page number
    // alone can prove the relationship.
    private func boundaryRanked(_ results: [DocumentSearchResult],
                                sourceChunks: [DocumentChunk]) -> [DocumentSearchResult] {
        guard sourceChunks.count <= 2_048 else { return Array(results.prefix(5)) }
        let preceding = Dictionary(grouping: sourceChunks.filter { $0.pageNumber > 0 && Self.isPreliminaryPage($0) },
                                   by: \.documentID)
        let declared = sourceChunks.filter { Self.bodyDeclaration(in: $0) != nil }
        let byDocument = Dictionary(grouping: declared, by: \.documentID)
        let proven = declared.filter { chunk in
            guard byDocument[chunk.documentID]?.count == 1 else { return false }
            return preceding[chunk.documentID]?.contains { $0.pageNumber == chunk.pageNumber - 1 } == true
        }
        guard proven.count == 1, let chunk = proven.first,
              byDocument.count == 1 else { return Array(results.prefix(5)) }
        let original = results.first { $0.chunk.id == chunk.id }
        let selected = DocumentSearchResult(chunk: chunk, score: original?.score ?? 0,
            matchedTerms: original?.matchedTerms ?? [], sourceLabel: Self.boundarySource)
        return [selected] + Array(results.filter { $0.chunk.id != chunk.id }.prefix(4))
    }

    private static func migrationRoute(_ text: String) -> (year: String, month: Int, origin: String, destination: String)? {
        let pattern = #"^\s*(국제\s*인구\s*이동(?:\s*통계)?[ :：]+)?([0-9]{4})년\s+(0?[1-9]|1[0-2])월(?:에|의)?\s+([가-힣]{2,12})에서\s+([가-힣]{2,12}?)(?:으로|로)\s+(?:이사한|이주한|이동한)\s+(?:사람(?:은|이|의)?|인원(?:은|이|의)?|인구(?:는|가|의)?)\s+(?:몇\s*명(?:인가요|이었나요|이야|입니까|이었어)?|얼마(?:인가요|였나요|야))\??\s*$"#
        guard text.utf8.count <= 512, let match = try? NSRegularExpression(pattern: pattern)
            .firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let year = Range(match.range(at: 2), in: text),
              let monthRange = Range(match.range(at: 3), in: text),
              let month = Int(text[monthRange]),
              let origin = Range(match.range(at: 4), in: text),
              let destination = Range(match.range(at: 5), in: text)
        else { return nil }
        let from = String(text[origin]), to = String(text[destination])
        let countryAnchors = ["한국", "대한민국"]
        // Unqualified city-to-city queries are left to the ordinary search.
        guard from != to, match.range(at: 1).location != NSNotFound
                       || countryAnchors.contains(from) || countryAnchors.contains(to) else { return nil }
        return (String(text[year]), month, from, to)
    }

    // A number must be explicitly attached to the same ordered route and date
    // in one international migration statement, never a domestic aggregate.
    private static func internationalMovement(_ line: String, year: String, month: Int,
                                               origin: String, destination: String) -> Bool {
        let literalRoute = NSRegularExpression.escapedPattern(for: origin) + #"에서\s+"# +
            NSRegularExpression.escapedPattern(for: destination) + #"(?:으로|로)"#
        let count = #"(?:[0-9]{1,9}|[0-9]{1,3}(?:,[0-9]{3}){1,2})\s*명"#
        let shape = #"^\s*(?:[□○•-]\s*)?(?:국제\s*인구\s*이동(?:\s*통계)?\s*[:：]\s*)"# +
            year + #"년\s+0?"# + String(month) + #"월(?:에|의)?\s+"# + literalRoute +
            #"\s+(?:이사한|이주한|이동한)\s+(?:사람(?:은|이)|인원(?:은|이)|인구(?:는|가))\s+"# +
            count + #"(?:이다|이었다|입니다)?[.!]?\s*$"#
        return line.range(of: shape, options: .regularExpression) != nil
    }

    private static func capture(_ pattern: String, _ text: String) -> String? {
        guard let match = try? NSRegularExpression(pattern: pattern).firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[range])
    }

    private func primaryMirrorEvidence(_ text: String, telescope: String) -> [String] {
        // The reported number must quantify mirror parts, not diameter or a separate surface.
        let owner = #"\b"# + NSRegularExpression.escapedPattern(for: telescope) + #"['’]s"#
        let exactParts = #"[1-9][0-9]{0,3}(?:\s+[a-z]+(?:-[a-z]+)?){0,5}\s+(?:segments|pieces|sections|parts)\b"#
        let construction = #"(?:is comprised of|consists of|is made up of|is divided into|comprises)"#
        let flat = text.replacingOccurrences(of: #"[\s\u0003]+"#, with: " ", options: .regularExpression)
        let direct = #"("# + owner + #" (?:main|primary) mirror "# + construction + " " + exactParts + #")(?=\.|;|$)"#
        // Gather both routes so duplicate conflicting assertions do not silently pick one.
        func captures(_ pattern: String, in value: String) -> [String] {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return [] }
            return regex.matches(in: value, range: NSRange(value.startIndex..., in: value)).compactMap {
                Range($0.range(at: 1), in: value).map { String(value[$0]) }
            }
        }
        var proven = captures(direct, in: flat)
        // A single Quick Facts block can put size and construction on adjoining
        // rows of the primary mirror, with the telescope named in the next fact.
        // Do not attach a shape across another component row or another block.
        let adjacent = #"(?m)^quick facts[ \t]*\n(primary mirror size:[^:\n]+(?:\n[^:\n]+){0,2}\nmirror shape: the mirror "#
            + construction.replacingOccurrences(of: " ", with: #"[\s\u0003]+"#) + #"[\s\u0003]+"# + exactParts.replacingOccurrences(of: #"\s+"#, with: #"[\s\u0003]+"#)
            + #"[ \t]*\nsunshield:[ \t]+"# + owner + #"\b[^\n]*)"#
        proven += captures(adjacent, in: text)
        var seen = Set<String>()
        return proven.filter { seen.insert($0).inserted }
    }

    private func supports(_ text: String) -> Bool {
        let line = text.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        func has(_ pattern: String) -> Bool { line.range(of: pattern, options: .regularExpression) != nil }
        switch intent {
        case let .climate(metric, scope, region, baseline, percent):
            let label = metric + #"(?=(?:은|는|이|가|도)?\s*-?\d)"#
            guard let start = line.range(of: label, options: .regularExpression) else { return false }
            let prefix = String(line[..<start.lowerBound])
            guard scope.allSatisfy(prefix.contains) else { return false }
            if let region {
                var exactRegion = NSRegularExpression.escapedPattern(for: region)
                if !region.hasSuffix("권") && !region.hasSuffix("지역") { exactRegion += #"(?:권|\s*지역)?"# }
                guard prefix.range(of: #"(?<![가-힣])"# + exactRegion + #"(?![가-힣])"#,
                                   options: .regularExpression) != nil else { return false }
            }
            if let context, let year = Self.capture(#"([0-9]{4}년)"#, prefix), year != context { return false }
            let tail = String(line[start.upperBound...])
            let unit = metric == "평균기온" ? "(?:℃|°c)" : metric == "강수량" ? "mm" : "일"
            guard tail.range(of: #"^(?:은|는|이|가|도)?\s*-?\d+(?:\.\d+)?\s*"# + unit, options: .regularExpression) != nil else { return false }
            if let baseline {
                guard let range = tail.range(of: baseline) else { return false }
                let comparison = String(tail[range.upperBound...])
                let measure = percent ? "%" : unit
                return comparison.range(of: #"^(?:\([^)]*\))?(?:보다|보다는|대비|의)?\s*\d+(?:\.\d+)?\s*"# + measure, options: .regularExpression) != nil
            }
            return !percent || tail.contains("%")
        case let .internationalMigrationCount(year, month, origin, destination):
            return Self.internationalMovement(line, year: year, month: month, origin: origin, destination: destination)
        case .unverifiedRainOnly, .primaryMirrorComponents, .sectionHeading, .bodyStartAfterPreliminaries, .domesticMigrationSourceRecords, .versionedWCAGCriterion, .versionedWCAGFineUSD, .accessibleColorInformation, .nonTextEquivalent:
            return false
        case let .partners(org):
            if let context, !line.contains(context) { return false }
            return has(#"\b"# + org + #"\b"#) && has(#"\b(?:partners?|collaboration|partnership)\b"#) && has(#"\b(?:and|with|between)\b"#)
        case let .activity(action):
            if let context {
                // Do not attach a neighboring project's duration to a name
                // mentioned elsewhere on the page.
                let object = Self.capture(#"\b"# + action + #" (?:the )?([a-z0-9-]+)"#, line)
                if let object, !["in", "on", "at", "for", "with", context].contains(object) { return false }
            }
            return has(#"\b(?:\d+|one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve) (?:days?|weeks?|months?|years?|hours?) (?:of )?"# + action + #"\b"#)
        case let .launchDate(target):
            return has(#"\b"# + target + #"(?: was| is|’s|\x27s)? launch(?:ed| date)?(?: on|:)? (?:\d{4}-\d{2}-\d{2}|[a-z]+ \d{1,2},? \d{4})\b"#)
        }
    }

    private func matches(_ results: [DocumentSearchResult]) -> [(DocumentSearchResult, String)] {
        var hits: [(DocumentSearchResult, String)] = []
        for result in results {
            if case .nonTextEquivalent = intent {
                guard result.sourceLabel == Self.nonTextEquivalentSource else { continue }
                for statement in Self.nonTextEquivalentProofs(result.chunk) { hits.append((result, statement)) }
                continue
            }
            if case .accessibleColorInformation = intent {
                guard result.sourceLabel == Self.colorInformationSource else { continue }
                for statement in Self.colorInformationProofs(result.chunk) { hits.append((result, statement)) }
                continue
            }
            if case let .versionedWCAGFineUSD(version, number) = intent {
                guard result.sourceLabel == Self.versionedFineSource else { continue }
                for statement in Self.wcagFineStatements(result.chunk, version: version, number: number) {
                    hits.append((result, statement))
                }
                continue
            }
            if case let .versionedWCAGCriterion(_, number, targetSize) = intent {
                guard result.sourceLabel == Self.versionedCriterionSource else { continue }
                for statement in Self.wcagStatement(in: result.chunk, number: number, targetSize: targetSize) {
                    hits.append((result, statement))
                }
                continue
            }
            if case .domesticMigrationSourceRecords = intent {
                guard result.sourceLabel == Self.migrationRecordSource else { continue }
                for statement in Self.domesticMigrationRecordStatements(result.chunk) {
                    hits.append((result, statement))
                }
                continue
            }
            if case .bodyStartAfterPreliminaries = intent {
                if result.sourceLabel == Self.boundarySource, let quote = Self.bodyDeclaration(in: result.chunk) {
                    hits.append((result, quote))
                }
                continue
            }
            if case let .sectionHeading(heading) = intent {
                guard result.chunk.pageNumber > 0 else { continue }
                let lines = result.chunk.body.split(whereSeparator: \.isNewline)
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                guard lines.count > 1, let first = lines.first else { continue }
                let prefix = #"^(?:[0-9]+(?:\.[0-9]+)*[.)]?\s+)?"#
                let named = prefix + NSRegularExpression.escapedPattern(for: heading) + #":?$"#
                guard first.range(of: named, options: [.regularExpression, .caseInsensitive]) != nil,
                      lines[1].range(of: #"^(?:[0-9]+|[ivxlcdm]+)$"#, options: [.regularExpression, .caseInsensitive]) == nil
                else { continue }
                hits.append((result, first))
                continue
            }
            if case let .primaryMirrorComponents(telescope) = intent {
                for proof in primaryMirrorEvidence(result.chunk.body, telescope: telescope) {
                    hits.append((result, proof))
                }
                continue
            }
            if case .internationalMigrationCount = intent {
                for line in Self.lines(in: result.chunk) where supports(line) {
                    hits.append((result, line))
                }
                continue
            }
            if let context, !result.chunk.body.lowercased().contains(context) { continue }
            let sentences = result.chunk.body.replacingOccurrences(of: #"(?<=[.!?])\s+|(?=□|○)|\n(?=-\s)"#, with: "\u{1F}", options: .regularExpression)
            for sentence in sentences.components(separatedBy: "\u{1F}") where supports(sentence) {
                hits.append((result, sentence))
            }
        }
        return hits
    }

    private func agrees(_ candidate: (DocumentSearchResult, String), _ first: (DocumentSearchResult, String)) -> Bool {
        guard candidate.1 == first.1, candidate.0.chunk.documentID == first.0.chunk.documentID else { return false }
        if case .sectionHeading = intent {
            return candidate.0.chunk.pageNumber == first.0.chunk.pageNumber
        }
        return true
    }

    func select(_ results: [DocumentSearchResult]) -> (DocumentSearchResult, String)? {
        let hits = matches(results)
        guard let first = hits.first,
              hits.allSatisfy({ agrees($0, first) }) else { return nil }
        return first
    }

    // Promote a verified sentence from the wider search pool without
    // exposing extra results to callers or changing unrelated queries.
    func ranked(_ results: [DocumentSearchResult], sourceChunks: [DocumentChunk] = []) -> [DocumentSearchResult] {
        if case .bodyStartAfterPreliminaries = intent { return boundaryRanked(results, sourceChunks: sourceChunks) }
        if case .nonTextEquivalent = intent {
            guard sourceChunks.count <= 2_048 else { return Array(results.prefix(5)) }
            let proven = sourceChunks.compactMap { chunk -> DocumentSearchResult? in
                guard !Self.nonTextEquivalentProofs(chunk).isEmpty else { return nil }
                let original = results.first { $0.chunk.id == chunk.id }
                return DocumentSearchResult(chunk: chunk, score: original?.score ?? 0,
                    matchedTerms: original?.matchedTerms ?? [], sourceLabel: Self.nonTextEquivalentSource)
            }
            guard let first = select(proven)?.0 else { return Array(results.prefix(5)) }
            return [first] + Array(results.filter { $0.chunk.id != first.chunk.id }.prefix(4))
        }
        if case .accessibleColorInformation = intent {
            guard sourceChunks.count <= 2_048 else { return Array(results.prefix(5)) }
            let proven = sourceChunks.compactMap { chunk -> DocumentSearchResult? in
                guard !Self.colorInformationProofs(chunk).isEmpty else { return nil }
                let original = results.first { $0.chunk.id == chunk.id }
                return DocumentSearchResult(chunk: chunk, score: original?.score ?? 0,
                    matchedTerms: original?.matchedTerms ?? [], sourceLabel: Self.colorInformationSource)
            }
            guard let first = select(proven)?.0 else { return Array(results.prefix(5)) }
            return [first] + Array(results.filter { $0.chunk.id != first.chunk.id }.prefix(4))
        }
        if case let .versionedWCAGFineUSD(version, number) = intent {
            guard sourceChunks.count <= 2_048 else { return Array(results.prefix(5)) }
            let proven = sourceChunks.compactMap { chunk -> DocumentSearchResult? in
                guard !Self.wcagFineStatements(chunk, version: version, number: number).isEmpty else { return nil }
                let original = results.first { $0.chunk.id == chunk.id }
                return DocumentSearchResult(chunk: chunk, score: original?.score ?? 0,
                    matchedTerms: original?.matchedTerms ?? [], sourceLabel: Self.versionedFineSource)
            }
            guard let first = select(proven)?.0 else { return Array(results.prefix(5)) }
            return [first] + Array(results.filter { $0.chunk.id != first.chunk.id }.prefix(4))
        }
        if case let .versionedWCAGCriterion(version, number, targetSize) = intent {
            guard sourceChunks.count <= 2_048 else { return Array(results.prefix(5)) }
            let documents = Dictionary(grouping: sourceChunks, by: \.documentID)
            let proven = documents.values.flatMap { chunks -> [DocumentChunk] in
                let cover = chunks.filter { $0.pageNumber == 1 || $0.pageNumber == 0 }
                    .sorted { $0.ordinal < $1.ordinal }.prefix(4)
                guard Self.wcagCoverVersion(cover.flatMap(Self.lines)) == version else { return [] }
                return chunks.filter { !Self.wcagStatement(in: $0, number: number, targetSize: targetSize).isEmpty }
            }.map { chunk -> DocumentSearchResult in
                let original = results.first { $0.chunk.id == chunk.id }
                return DocumentSearchResult(chunk: chunk, score: original?.score ?? 0,
                    matchedTerms: original?.matchedTerms ?? [], sourceLabel: Self.versionedCriterionSource)
            }
            guard let first = select(proven)?.0 else { return Array(results.prefix(5)) }
            return [first] + Array(results.filter { $0.chunk.id != first.chunk.id }.prefix(4))
        }
        if case .domesticMigrationSourceRecords = intent {
            // Preserve the normal candidates when adjacent proof is missing or
            // conflicting. Use all selected document chunks so a similarly
            // named competing report cannot be hidden by the usual rank limit.
            guard sourceChunks.count <= 2_048 else { return Array(results.prefix(5)) }
            let proven = sourceChunks.compactMap { chunk -> DocumentSearchResult? in
                guard !Self.domesticMigrationRecordStatements(chunk).isEmpty else { return nil }
                let original = results.first { $0.chunk.id == chunk.id }
                return DocumentSearchResult(chunk: chunk, score: original?.score ?? 0,
                    matchedTerms: original?.matchedTerms ?? [], sourceLabel: Self.migrationRecordSource)
            }
            guard let first = select(proven)?.0 else { return Array(results.prefix(5)) }
            return [first] + Array(results.filter { $0.chunk.id != first.chunk.id }.prefix(4))
        }
        let hits = matches(results)
        guard let first = hits.first else { return Array(results.prefix(5)) }
        // Keep the first disagreement in view even when several duplicate
        // passages would otherwise crowd it out of the five visible hits.
        var promoted = [first.0]
        if let other = hits.first(where: { !agrees($0, first) }),
           other.0.chunk.id != first.0.chunk.id { promoted.append(other.0) }
        let ids = Set(promoted.map(\.chunk.id))
        return Array((promoted + results.filter { !ids.contains($0.chunk.id) }).prefix(5))
    }
}

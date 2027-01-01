import Foundation

/// Literal proof for narrow technical scalar requests. A neighboring row,
/// electrical device or unit cannot answer a more specific question.
struct ScopedTechnicalScalarEvidence {
    private enum Kind {
        case threshold(field: String, subject: String, excluded: String)
        case battery(target: String, chemistry: String?, format: String?)
        case concentration(owner: String)
        case explicitMoney([String])
        case firstRequiredDate(owner: String, action: String)
        case recurring(owner: String, action: String)
        case prescribedDuration(actor: String, action: String, objective: String, unit: String)
    }
    private let kind: Kind
    private let english: Bool

    init?(_ query: String) {
        let contrast = Self.groups(
            #"^\s*what\s+([a-z][a-z -]{0,54}?(?:depth|width|thickness|height|length|diameter|clearance))\s+is\s+below\s+the\s+minimum\s+for\s+(?:the\s+)?([a-z][a-z -]{1,54}?),\s*not\s+(?:the\s+)?([a-z][a-z -]{1,45}?)\s*\??\s*$"#, query)
        if contrast.count == 3 {
            kind = .threshold(field: contrast[0], subject: contrast[1], excluded: contrast[2])
            english = true
            return
        }
        let paired = Self.groups(
            #"^\s*([가-힣0-9 -]{2,24}?)에\s*(?:넣는|쓰는|사용하는)\s*(?:([가-힣]{2,12})\s+)?건전지의\s*전압과\s*규격은\s*(?:무엇인가요|뭔가요)\s*[?？]?\s*$"#, query)
        if paired.count == 2 {
            kind = .battery(target: paired[0], chemistry: paired[1].isEmpty ? nil : paired[1], format: nil)
            english = false
            return
        }
        let single = Self.groups(
            #"^\s*(?:이\s+)?([가-힣0-9 -]{2,24}?)에서\s+((?-i:[A-Z]{1,5}[0-9]{0,4}))\s*형(?:\([^)]{1,24}\))?\s*건전지\s*(?:한\s*개에\s*)?(?:요구되는\s*)?전압은\s*얼마(?:인가요|입니까|예요)?\s*[?？]?\s*$"#, query)
        if single.count == 2 {
            kind = .battery(target: single[0], chemistry: nil, format: single[1])
            english = false
            return
        }
        let concentration = Self.groups(
            #"^\s*([가-힣0-9 -]{3,68}?)의\s*농도는\s*(?:정확히\s*)?몇\s*ppm인가요\s*[?？]?\s*$"#, query)
        if concentration.count == 1 {
            kind = .concentration(owner: concentration[0])
            english = false
            return
        }
        let recurring = Self.groups(
            #"^\s*(?:(?:[^?；\n]{0,90}?\s)?(?:청소|세척|점검|교체|보수|정비)\s*주기\s*표에서\s+)?([가-힣0-9 -]{2,36}?)(?:은|는|이|가|을|를)\s+얼마나\s+자주\s+(청소하|세척하|씻으|씻어|점검하|교체하|보수하|정비하)(?:나요|는지|라고\s*권장하나요|라고\s*하나요|야\s*하나요)?\s*[?？]?\s*$"#, query)
        if recurring.count == 2 {
            kind = .recurring(owner: recurring[0], action: recurring[1])
            english = false
            return
        }
        let prescribed = Self.groups(
            #"^\s*how\s+many\s+(seconds?|minutes?|hours?)\s+must\s+(?:the\s+)?(operator|inspector|technician|tester|worker|user|driver|examiner)\s+([a-z][a-z -]{3,55}?)\s+to\s+complete\s+(?:the\s+)?([a-z][a-z -]{3,65}?)\s*\??\s*$"#, query)
        if prescribed.count == 4 {
            kind = .prescribedDuration(actor: prescribed[1], action: prescribed[2], objective: prescribed[3], unit: prescribed[0])
            english = true
            return
        }
        if let amount = Self.explicitMoney(query) {
            kind = .explicitMoney(amount.patterns)
            english = amount.english
            return
        }
        let firstDate = Self.groups(
            #"^\s*(?:이\s+(?:안내서|설명서|문서|자료|표)에서\s+)?(?:이\s+)?([가-힣A-Za-z0-9 -]{2,60}?)의\s+(?:최초|첫(?:\s*번째)?)\s+(?:의무|필수)\s+(청소|세척|점검|교체|설치|정비|보수|검사|보고|제출)\s*(?:날짜|일)(?:은|는|이|가)\s*몇\s*년\s*몇\s*월\s*며칠인가요\s*[?？]?\s*$"#, query)
        if firstDate.count == 2 {
            kind = .firstRequiredDate(owner: firstDate[0], action: firstDate[1])
            english = false
            return
        }
        return nil
    }

    func answer(from results: [DocumentSearchResult], originals: [DocumentChunk]) -> GroundedAnswer {
        var hits: [(DocumentSearchResult, String)] = []
        let ids = Set(results.map(\.chunk.id))
        let source = Dictionary(grouping: originals.filter { ids.contains($0.id) }, by: \.id)
        for result in results {
            let row = result.chunk
            guard let copies = source[row.id], copies.count == 1, let original = copies.first,
                  Data(original.body.utf8) == Data(row.body.utf8), original.citation == result.citation,
                  original.documentID == row.documentID, original.pageNumber == row.pageNumber,
                  original.ordinal == row.ordinal, original.sourceLineRange == row.sourceLineRange,
                  row.pageNumber > 0 || row.sourceLineRange != nil else { continue }
            let quotes = switch kind {
            case let .threshold(field, subject, excluded):
                threshold(row, field: field, subject: subject, excluded: excluded, originals: originals)
            case let .battery(target, chemistry, format):
                battery(row.body, target: target, chemistry: chemistry, format: format)
            case let .concentration(owner):
                Self.quotes(#"(?m)^\h*"# + Self.phrase(owner) + #"의\s*농도는\s*\d+(?:\.\d+)?\s*ppm(?:입니다|이다)?\h*\.?\h*$"#, row.body)
            case let .recurring(owner, action):
                recurring(row.body, owner: owner, action: action)
            case let .prescribedDuration(actor, action, objective, unit):
                prescribedDuration(row.body, actor: actor, action: action, objective: objective, unit: unit)
            case let .explicitMoney(patterns):
                patterns.flatMap { Self.quotes($0, row.body) }
            case let .firstRequiredDate(owner, action):
                Self.firstRequiredDate(row.body, owner: owner, action: action)
            }
            for quote in quotes { hits.append((result, quote)) }
        }
        // Do not choose among conflicting figures in the retrieved scope.
        let unique = Set(hits.map { $0.0.chunk.documentID.uuidString + "|" + $0.1 })
        guard unique.count == 1, let (source, quote) = hits.first else {
            return GroundedAnswer(state: .insufficientEvidence, title: english ? "No matching measurement found" : "해당 수치를 확인하지 못했습니다",
                summary: english ? "The source did not establish the requested subject and measurement together." : "요청한 대상과 규격의 수치가 원문에 함께 있는지 확인하지 못했습니다.",
                highlights: [], snippets: [], confidenceLabel: "근거 부족", sourceCount: 0,
                footerNote: "다른 항목이나 다른 단위의 값을 대신 인용하지 않았습니다.")
        }
        return GroundedAnswer(state: .grounded, title: english ? "Source measurement" : "원문에서 확인한 수치",
            summary: quote, highlights: [], snippets: [EvidenceSnippet(title: source.chunk.title,
                body: source.chunk.body, citation: source.citation, sourceChunkID: source.chunk.id)],
            confidenceLabel: "원문 확인", sourceCount: 1, footerNote: "요청한 대상과 수치가 함께 명시된 원문입니다.")
    }

    private func threshold(_ row: DocumentChunk, field: String, subject: String, excluded: String, originals: [DocumentChunk]) -> [String] {
        let subjectPattern = Self.phrase(subject)
        let excludedPattern = #"\b"# + Self.phrase(excluded) + #"\b"#
        let context = originals.filter { $0.documentID == row.documentID && (row.pageNumber > 0 ? $0.pageNumber == row.pageNumber : $0.id == row.id) }
        guard context.count <= 12, context.reduce(0, { $0 + $1.body.utf8.count }) <= 12_288 else { return [] }
        let requestedBase = field.split(separator: " ").first.map(String.init) ?? field
        let genericOwner = Self.has(#"^\s*(?:ordinary|standard|regular|normal)\s+"#, subject)
            && Self.has(#"\b"# + Self.phrase(requestedBase) + #"s?\b"#, subject)
        let contrastFact = excludedPattern + #"[^.!?;]{0,95}\b(?:below|under|less\s+than)\s+\d+(?:\.\d+)?\s*(?:mm|cm|metres?|meters?|inches?|in)\b"#
        let hasContrast = genericOwner && context.contains { Self.has(contrastFact, $0.body) }
        let prefix = #"(?m)^\h*(?:\d{1,2}\.\h*)?(?:the\h+)?"#
        let relation = #"\h+(?:is|are)\h+(?:less\h+than|below|under)\h+\d+(?:\.\d+)?\h*(?:mm|cm|metres?|meters?|inches?|in)(?![\p{L}])[^.!?;\n]{0,100}(?:\n(?!\h*\d+\.)[^.!?;\n]{1,100})?\.?"#
        let fieldPattern = Self.phrase(field)
        let explicitlyOwned = prefix + fieldPattern + #"\h+(?:for|of)\h+(?:the\h+)?"# + subjectPattern + relation
        let bare = prefix + fieldPattern + relation
        let patterns = hasContrast ? [explicitlyOwned, bare] : [explicitlyOwned]
        return patterns.flatMap { Self.quotes($0, row.body) }.filter { !Self.has(excludedPattern, $0) }
    }

    private func battery(_ body: String, target: String, chemistry: String?, format: String?) -> [String] {
        let owner = Self.phrase(target)
        let heading = #"^"# + owner + #"(?:의)?\h+건전지\h+(?:끼우기|넣기|교체|장착|규격|사양)$"#
        let kind = chemistry.map { Self.phrase($0) + #"\h+"# } ?? #"(?:[가-힣]{2,12}\h+)?"#
        let volts = #"\d+(?:\.\d+)?\h*V"#
        let size = format.map(NSRegularExpression.escapedPattern(for:)) ?? #"(?-i:[A-Z]{1,5}[0-9]{0,4})"#
        let paired = kind + #"건전지\h+"# + volts + #",?\h+"# + size + #"\h*형(?:을|를)\h+사용(?:하세요|합니다)\.?$"#
        let labels = size + #"\h*형\h+건전지(?:의)?\h+전압은\h*"# + volts + #"(?:입니다|이다)?\.?$"#
        let assertions = format == nil ? [paired] : [paired, labels]
        let lines = body.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
        return lines.indices.compactMap { i -> String? in
            guard i > 0, Self.has(heading, lines[i-1]),
                  assertions.contains(where: { Self.has("^" + $0, lines[i]) }) else { return nil }
            return lines[i]
        }
    }

    private func recurring(_ body: String, owner: String, action: String) -> [String] {
        let cleaning = ["청소하", "세척하", "씻으", "씻어"].contains(action)
        let label = cleaning ? #"(?:청소|세척)"# : Self.phrase(String(action.dropLast()))
        let verb = cleaning ? #"(?:청소하|세척하|씻으|씻어)"# : Self.phrase(action)
        let ownerPattern = Self.phrase(owner)
        let period = #"(?:\d+\s*(?:일|주|개월|달|년)에\s*(?:한|두|세|네|\d+)\s*번|\d+\s*(?:일|주|개월|달|년)\s*마다|매\s*(?:일|주|월|년))"#
        let direct = #"(?m)(?:^|(?<=[.!?;])\h+)[•-]?\h*"# + ownerPattern
            + #"(?:은|는|이|가|을|를)\h+"# + period + #"\h+"# + verb
            + #"(?:세요|십시오|야\s*합니다|라고\s*권장합니다)(?=[.!?;]|$)"#
        // Same cadence heading, literal row and immediate interval. A
        // differently named row or a different activity ends eligibility.
        var found = Self.quotes(direct, body)
        let lines = body.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
        let title = #"^(?:[가-힣0-9 -]{1,25}\h+)?"# + label + #"\h*주기(?:\h*표)?$"#
        for heading in lines.indices where !lines[heading].contains("이름") && Self.has(title, lines[heading]) {
            let last = min(heading + 7, lines.count - 1)
            guard last > heading else { continue }
            for row in (heading + 1)...last where Self.has("^" + ownerPattern + "$", lines[row]) {
                guard (heading+1 == row || lines[(heading+1)..<row].allSatisfy({
                    $0.isEmpty || Self.has(#"^[가-힣 ]{1,34}이름[가-힣 ]{0,30}주기$"#, $0)
                })), row < last else { continue }
                for candidate in (row + 1)...last {
                    let text = lines[candidate]
                    if Self.has(#"^[•-]?\h*"# + period + #"(?:\h*권장)?$"#, text) {
                        let end = candidate + 1 < lines.count && lines[candidate+1] == "권장" ? candidate + 1 : candidate
                        found.append(lines[heading...end].joined(separator: "\n"))
                        break
                    }
                    if !Self.has(#"^[•-]\h*[가-힣 ]{1,32}\h+(?:가능|불가)$"#, text) { break }
                }
            }
        }
        return found
    }

    private func prescribedDuration(_ body: String, actor: String, action: String, objective: String, unit: String) -> [String] {
        let role = #"(?:the\h+)?"# + Self.phrase(actor)
        let procedure = #"(?:the\h+)?"# + Self.phrase(objective)
        let actionProof = role + #"\h+must\h+"# + Self.phrase(action)
        let stem = unit.lowercased().hasSuffix("s") ? String(unit.lowercased().dropLast()) : unit.lowercased()
        let time = #"\h+for\h+\d+(?:\.\d+)?\h+"# + NSRegularExpression.escapedPattern(for: stem) + "s?"
        let prefix = #"(?m)(?:^|(?<=[.!?;])\h+)\h*(?:[•-]\h*)?"#
        let end = #"(?=[.!?;]|$)"#
        return Self.quotes(prefix + #"to\h+complete\h+"# + procedure + #",\h+"# + actionProof + time + end, body)
            + Self.quotes(prefix + actionProof + time + #"\h+to\h+complete\h+"# + procedure + end, body)
    }

    private static func explicitMoney(_ query: String) -> (patterns: [String], english: Bool)? {
        let en = groups(
            #"^\s*how\s+many\s+(pounds?|dollars?|euros?)\s+(?:is|are)\s+(?:the\s+)?((?:(?:automatic|fixed|statutory|maximum|minimum)\s+)?(?:fine|penalty|fee|charge))\s+for\s+(?:(?:a|an|the)\s+)?([a-z0-9][a-z0-9 -]{2,72}?)(?:\s+in\s+(?:this|the)\s+(?:manual|document|guide|notice))?\s*\??\s*$"#, query)
        let begin = #"(?m)(?:^|(?<=[.!?;])\h+)\h*(?:[•-]\h*)?"#
        let end = #"(?=[.!?;。]|$)"#
        if en.count == 3 {
            let numeral = #"\d[\d,]*(?:\.\d+)?"#
            let currency = switch en[0].lowercased() {
            case "pound", "pounds": "(?:£\\h*" + numeral + "|" + numeral + #"\h+(?:GBP|pounds?))"#
            case "euro", "euros": "(?:€\\h*" + numeral + "|" + numeral + #"\h+(?:EUR|euros?))"#
            default: "(?:\\$\\h*" + numeral + "|" + numeral + #"\h+(?:USD|dollars?))"#
            }
            let label = #"(?:the\h+)?"# + phrase(en[1])
            let condition = #"for\h+(?:(?:a|an|the)\h+)?"# + phrase(en[2])
            let action = #"\h+(?:is|was)\h+"# + currency
            return ([begin + label + #"\h+"# + condition + action + end,
                     begin + condition + #",\h+"# + label + action + end], true)
        }
        let money = #"\d[\d,]*(?:\.\d+)?\h*(?:억\h*원|만\h*원|천\h*원|원)(?:입니다|이다|예요|으로\h*정해졌습니다)?"#
        let copula = #"(?:(?:은|는|이|가)\h*|[ \t]*[:：=]\h*)"#
        let cost = #"(?:비용|요금|수수료|비)"#
        let scope = #"(?:이\s+(?:안내서|설명서|문서|자료|표)에서\s+)?"#
        let ko = groups(#"^\s*"# + scope + #"([가-힣A-Za-z0-9 -]{2,40}?)(?:이|가)\s+([가-힣A-Za-z0-9 -]{2,45}?)(?:을|를)\s+(교체|설치|수리|청소|세척|운송|배송|점검)하는\s*데\s*청구하는\s*"# + cost
            + #"(?:은|는)\s*(?:정확히\s*)?몇\s*원인가요\s*[?？]?\s*$"#, query)
        if ko.count == 3 {
            let provider = phrase(ko[0]), owner = phrase(ko[1]), service = phrase(ko[2])
            return ([begin + provider + #"(?:이|가)\h+"# + owner + #"(?:을|를)\h+"# + service
                       + #"하는\h*(?:데\h*청구하는\h*)?"# + cost + copula + money + end,
                     begin + provider + #"의\h+"# + owner + #"의?\h+"# + service + #"\h*"# + cost + copula + money + end], false)
        }
        let named = groups(#"^\s*"# + scope + #"([가-힣A-Za-z0-9 -]{2,36}?(?:의\s+[가-힣A-Za-z0-9 -]{2,36}?)?)\s+(교체|설치|수리|청소|세척|운송|배송|점검)\s*"# + cost
            + #"(?:은|는)\s*(?:정확히\s*)?몇\s*원인가요\s*[?？]?\s*$"#, query)
        if named.count == 2 {
            return ([begin + phrase(named[0]) + #"(?:의\h*|\h+)"# + phrase(named[1])
                     + #"\h*"# + cost + copula + money + end], false)
        }
        return nil
    }

    private static func firstRequiredDate(_ body: String, owner: String, action: String) -> [String] {
        let date = #"([12]\d{3})년\s*(\d{1,2})월\s*(\d{1,2})일"#
        let first = #"(?:최초|첫(?:\s*번째)?)\h+(?:의무|필수)\h+"#
        let label = phrase(owner) + #"의\h+"# + first + phrase(action) + #"\h*(?:날짜|일)(?:은|는|이|가)\h*"# + date
        let suffix = #"(?:입니다|이다|로\h*지정(?:되었|됐)습니다|에\h*실시합니다)(?=[.!?;。]|$)"#
        let pattern = #"(?m)(?:^|(?<=[.!?;])\h+)\h*(?:[•-]\h*)?"# + label + suffix
        let calendar = Calendar(identifier: .gregorian)
        return quotes(pattern, body).filter { quote in
            let parts = groups(date, quote).compactMap(Int.init)
            guard parts.count == 3 else { return false }
            let input = DateComponents(year: parts[0], month: parts[1], day: parts[2])
            guard let real = calendar.date(from: input) else { return false }
            let check = calendar.dateComponents([.year, .month, .day], from: real)
            return check.year == input.year && check.month == input.month && check.day == input.day
        }
    }

    private static func phrase(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).map { NSRegularExpression.escapedPattern(for: String($0)) }.joined(separator: #"\h+"#)
    }

    private static func has(_ pattern: String, _ text: String) -> Bool {
        text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    private static func groups(_ pattern: String, _ text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text))
        else { return [] }
        return (1..<match.numberOfRanges).map { Range(match.range(at: $0), in: text).map { String(text[$0]) } ?? "" }
    }

    private static func quotes(_ pattern: String, _ text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return [] }
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap {
            Range($0.range, in: text).map { String(text[$0]).trimmingCharacters(in: .whitespacesAndNewlines) }
        }
    }
}

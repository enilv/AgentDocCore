import Foundation

/// A bounded second pass over the original PDF chunks of one selected document.
/// A heading, row and qualification may sit in different chunks, never on
/// different pages. The result list retains its lexical prefix.
struct AnnotatedPageEvidence {
    struct Proof {
        let summary: String
        // Literal anchors locate the chunks needed to audit this answer.
        let anchors: [String]
    }

    struct Page {
        let lines: [String]
        var text: String { lines.joined(separator: " ") }

        init(_ chunks: [DocumentChunk]) {
            lines = chunks.flatMap { $0.body.components(separatedBy: .newlines) }
        }

        // Both references and note bodies can be wrapped by PDF extraction.
        // Require a single marker in this table, in reading order. Never
        // borrow a note from another table that restarts its numbering.
        func note(after row: String, marker: String) -> [String]? {
            guard let start = lines.firstIndex(of: row) else { return nil }
            let following = lines[(start+1)...].prefix { !Self.isHeading($0) }
            let prefix = marker == "*" ? marker : marker + " "
            let matches = following.indices.filter { following[$0].hasPrefix(prefix) }
            guard matches.count == 1, let i = matches.first else { return nil }
            let rest = following[(i+1)...].prefix(3).prefix {
                !$0.hasPrefix("*") && $0.first?.isNumber != true
            }
            return [following[i]] + rest
        }

        static func isHeading(_ line: String) -> Bool {
            line.hasPrefix("❚") || line.hasPrefix("<") ||
                groups(#"^(?:table|표|appendix|section)\s*[\dA-Z]\b"#, line) != nil
        }
    }

    typealias Bind = (Page) -> Proof?
    private let bind: Bind
    private let keyword: String

    init?(_ question: String) {
        let q = question.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard q.utf8.count <= 512,
              let (keyword, bind) = Self.manual(q) ?? Self.report(q) ?? Self.annual(q) else { return nil }
        self.keyword = keyword
        self.bind = bind
    }

    func answer(originals: [DocumentChunk], results: inout [DocumentSearchResult]) -> GroundedAnswer? {
        guard !originals.isEmpty, originals.count <= 1200,
              let id = originals.first?.documentID,
              originals.allSatisfy({ $0.documentID == id && $0.pageNumber > 0 && $0.body.utf8.count <= 8192 })
        else { return nil }
        let pages = Dictionary(grouping: originals, by: \.pageNumber)
        var selection: (Proof, [DocumentChunk])?
        for page in pages.values {
            guard page.contains(where: { $0.body.localizedCaseInsensitiveContains(keyword) }) else { continue }
            let chunks = page.sorted { $0.ordinal < $1.ordinal }
            guard chunks.count <= 16,
                  zip(chunks, chunks.dropFirst()).allSatisfy({ $0.ordinal + 1 == $1.ordinal })
            else { return nil }
            guard let proof = bind(Page(chunks)) else { continue }
            guard selection == nil else { return nil }
            let sources = chunks.filter { chunk in proof.anchors.contains(where: chunk.body.contains) }
            guard !sources.isEmpty, proof.anchors.allSatisfy({ anchor in
                sources.contains { $0.body.contains(anchor) }
            }) else { return nil }
            selection = (proof, sources)
        }
        guard let (proof, sources) = selection else { return nil }
        let known = Set(results.map(\.chunk.id))
        results += sources.filter { !known.contains($0.id) }.map {
            DocumentSearchResult(chunk: $0, score: 0, matchedTerms: [], sourceLabel: "PDF page evidence")
        }
        let snippets = sources.map {
            EvidenceSnippet(title: $0.title, body: $0.body, citation: $0.citation, sourceChunkID: $0.id)
        }
        return GroundedAnswer(state: .grounded, title: "원문과 주석 확인", summary: proof.summary,
            highlights: [], snippets: snippets, confidenceLabel: "원문 확인", sourceCount: snippets.count,
            footerNote: "같은 페이지의 항목과 적용 조건을 함께 확인했습니다.")
    }

    static func groups(_ pattern: String, _ text: String) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        return (0..<match.numberOfRanges).map {
            Range(match.range(at: $0), in: text).map { String(text[$0]) } ?? ""
        }
    }

    static func soleMatch(_ pattern: String, _ text: String) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              regex.numberOfMatches(in: text, range: NSRange(text.startIndex..., in: text)) == 1 else { return nil }
        return groups(pattern, text)
    }

    static func compact(_ text: String) -> String { text.lowercased().filter { !$0.isWhitespace } }
}

extension Array where Element == String {
    fileprivate var soleLine: String? { count == 1 ? first : nil }
}

private extension AnnotatedPageEvidence {
    static func manual(_ q: String) -> (String, Bind)? {
        if q.contains("movie") || q.contains("clip") { return recording(q) }
        let k = compact(q)
        if k.contains("몇장"), groups("합친|합계|합산|전체|총크기", k) != nil {
            return combinedFileSize(q)
        }
        if k.contains("버퍼"), groups("어떻게|달라|변하", k) != nil,
           let iso = soleMatch(#"iso(\d+)"#, k)?[1],
           let setting = groups(#"버퍼(?:용량)?(?:은|는|이|가)?([가-힣a-z]+?)(?:을|를)?켜면"#, k)?[1],
           groups("몇|정확|얼마|퍼센트|끄면|또는|비교|[0-9]", k.replacingOccurrences(of: "iso" + iso, with: "")) == nil {
            return ("버퍼", { page in
                guard let row = page.lines.filter({ groups(#"버퍼 용량\s*\d+$"#, $0) != nil }).soleLine,
                      let marker = groups(#"(\d+)$"#, row)?[1],
                      let lines = page.note(after: row, marker: marker),
                      let note = groups("^" + marker + #" (ISO\s*"# + iso
                        + #"\s*에서 [^.]{0,60}버퍼[^.]{1,60}\.\s*([^.]{1,50}?)(?:이|가)\s*켜져 있으면 (?:줄어듭니다|늘어납니다|감소합니다|증가합니다)[^.]{0,20}\.)"#,
                        lines.joined(separator: " ")),
                      compact(note[2]) == setting else { return nil }
                return Proof(summary: note[1], anchors: [row] + lines)
            })
        }
        if k.contains("파일크기"), groups("합친|합계|합산|더한", k) != nil,
           let mode = groups(#"^([가-힣a-z]+모드)에서"#, k)?[1],
           let formats = soleMatch(#"([a-z]+(?:\(raw\))?)\+([a-z]+)\s+([a-z]+)"#, q),
           groups(#"몇|얼마|[0-9]|만의|제외|빼고|또는"#, k) == nil {
            let first = NSRegularExpression.escapedPattern(for: formats[1])
            let second = formats[2]
            let label = #"(?:^| )"# + first + #"\s*\+\s*"# + second + #"\s+"# + formats[3] + #" (\d+)$"#
            return (second, { page in
                guard let heading = page.lines.filter({ compact($0).contains("(" + mode + ")") }).soleLine,
                      let start = page.lines.firstIndex(of: heading) else { return nil }
                let block = page.lines[(start+1)...].prefix { !Page.isHeading($0) }
                let labels = block.indices.filter { i in
                    groups(label, block[max(i-1, block.startIndex)...i].joined(separator: " ")) != nil
                }
                guard labels.count == 1, let i = labels.first,
                      let header = block[..<i].filter({ compact($0).contains("파일크기") }).soleLine,
                      let marker = groups(label, block[max(i-1, block.startIndex)...i].joined(separator: " "))?[1],
                      let lines = page.note(after: block[i], marker: marker),
                      let statement = soleMatch(#"파일\s*크기는\s*"# + first + #"\s*(?:와|과)\s*"# + second
                        + #"\s*(?:이미지|파일)\s*를?\s*(?:합친|합산한|더한) 크기입니다\s*\."#, lines.joined(separator: " "))
                else { return nil }
                return Proof(summary: statement[0], anchors: [heading, header, block[i-1], block[i]] + lines)
            })
        }
        if let mode = groups(#"^([가-힣a-z]+)동영상"#, k)?[1],
           k.contains("몇초"), k.contains("한번"), k.contains("녹화"),
           groups(#"재생|[0-9]|비교|또는"#, k) == nil {
            return ("동영상", { page in
                guard let heading = page.lines.filter({ compact($0).hasSuffix(mode + "동영상") }).soleLine,
                      let start = page.lines.firstIndex(of: heading),
                      let row = page.lines[(start+1)...].prefix(while: { !Page.isHeading($0) })
                        .filter({ $0.contains("총 녹화 길이") && $0.hasSuffix("*") }).soleLine,
                      let lines = page.note(after: row, marker: "*"),
                      let note = groups(#"^\*\s*(1\s*회 촬영으로 최대 \d+ 초간 ([^.]+?)(?:을|를) 녹화할 수 있습니다\s*\.)"#,
                                        lines.joined(separator: " ")), compact(note[2]) == mode else { return nil }
                return Proof(summary: note[1], anchors: [heading, row] + lines)
            })
        }
        return nil
    }

    // The per-shot count qualifies the whole size column. Confirm the value
    // supplied in the question against a specific row before explaining it.
    static func combinedFileSize(_ q: String) -> (String, Bind)? {
        let pixels = #"([\d,]+)\s*[×x]\s*([\d,]+)"#
        let size = #"(\d+(?:\.\d+)?\s*[kmg]b)"#
        guard let request = groups(#"^([가-힣 ]+?)(?:으로|로) ([a-z]+ [a-z]+) "# + pixels, q),
              let amount = soleMatch(size, q)?[1],
              groups("제외|첫|각각|정확|마지막|평균|비교|빼고", q) == nil else { return nil }
        let mode = compact(request[1])
        let quality = request[2]
        return (quality, { page in
            guard let title = page.lines.filter({ compact($0).contains("(" + mode + "모드)") }).soleLine,
                  let start = page.lines.firstIndex(of: title) else { return nil }
            let table = page.lines[(start+1)...].prefix { !Page.isHeading($0) }
            guard let header = table.filter({ groups(#"파일 크기 \d+\b"#, $0) != nil }).soleLine,
                  let marker = groups(#"파일 크기 (\d+)\b"#, header)?[1],
                  let label = table.filter({ $0.lowercased() == quality }).soleLine,
                  let index = table.firstIndex(of: label), table[..<index].contains(header),
                  let note = page.note(after: header, marker: marker)?.first,
                  let total = groups("^" + marker + #" (\d+\s*회 촬영으로 기록되는 (?:화상|사진) \d+\s*장의 총 크기)$"#, note)
            else { return nil }
            let pattern = "^" + pixels + " " + size + #" \d+$"#
            let rows = table[(index+1)...].prefix { groups(pattern, $0) != nil }
            // A vertically centred label may be extracted *after* the first
            // row of the next group. Only take a complete run ending at the
            // linked note, never a row on the far side of another label.
            guard rows.endIndex < table.endIndex, table[rows.endIndex] == note,
                  let row = rows.filter({ line in
                      guard let cells = groups(pattern, line) else { return false }
                      return cells[1] == request[3] && cells[2] == request[4]
                  }).soleLine, let value = groups(pattern, row)?[3], compact(value) == compact(amount)
            else { return nil }
            return Proof(summary: "\(label) \(request[3]) × \(request[4]) · \(value) — \(total[1])",
                         anchors: [title, header, label, row, note])
        })
    }

    static func recording(_ q: String) -> (String, Bind)? {
        if q.contains("movies"), q.contains("uhs"), q.contains("speed class"),
           groups(#"\b(?:minimum|recommended|required|at least)\b"#, q) != nil,
           groups(#"\d|maximum|photos|still|except|instead"#, q) == nil {
            return ("UHS", { page in
                guard let row = page.lines.filter({ groups(#"^movies(?: movies)? (\d+)(?: \1)?$"#, $0) != nil }).soleLine,
                      let marker = row.split(separator: " ").last.map(String.init),
                      let note = page.note(after: row, marker: marker)?.first,
                      let text = groups("^" + marker + #" (use an? uhs speed class \d+ card or better\.)$"#, note)
                else { return nil }
                return Proof(summary: text[1], anchors: [row, note])
            })
        }
        guard let format = soleMatch(#"\b(\d{3,4}/\d{2,3}(?:\.\d{1,3})?)\s*([pi])\b"#, q),
              groups(#"\b(single (?:movie|clip)|one (?:movie|clip)|per (?:movie|clip)|individual movie)\b"#, q) != nil,
              groups(#"\b(how long|duration|how many minutes|limit per|length)\b"#, q) != nil,
              groups(#"\b(remaining|already|size|mb|photos|battery|number|compare|versus|after|except|only if|total length|restart|wait|delay|save|seconds|new clip|between|how long before|how long until)\b"#, q) == nil
        else { return nil }
        let mode = format[1] + " " + format[2].uppercased()
        let capacity = soleMatch(#"\b(\d+) *gb\b"#, q)
        let remainder = [format, capacity].compactMap { $0 }.reduce(q) { $0.replacingOccurrences(of: $1[0], with: "") }
        guard groups(#"\d"#, remainder) == nil else { return nil }
        return (format[1], { page in
            // PDFs can draw the same label twice. Accept only identical
            // duplicates, including the superscript identifying the note.
            let label = NSRegularExpression.escapedPattern(for: mode)
            let pattern = #"^(?:[a-z] ){0,2}"# + label + "(?: " + label + #")? (\d+)(?: \1)?$"#
            guard let row = page.lines.filter({ groups(pattern, $0) != nil }).soleLine,
                  let number = groups(pattern, row)?[1],
                  let note = page.note(after: row, marker: number)?.first,
                  let limit = groups("^" + number + #" (individual (?:movies|clips) can ?not exceed \d+ minutes in length\.)$"#, note)
            else { return nil }
            var anchors = [row, note]
            if let capacity {
                guard let i = page.lines.firstIndex(of: row),
                      let heading = page.lines[..<i].reversed().prefix(while: { !Page.isHeading($0) })
                        .filter({ groups(#"^(?:\d+ GB ?)+$"#, $0) != nil }).soleLine,
                      groups(#"\b"# + capacity[1] + #" GB\b"#, heading) != nil else { return nil }
                anchors.append(heading)
            }
            return Proof(summary: mode + " — " + limit[1], anchors: anchors)
        })
    }
}

private extension AnnotatedPageEvidence {

    // An annual lookup needs one explicit year and a complete numeric row.
    // Qualifiers outside the supported dimensions must not be discarded.
    static func annual(_ q: String) -> (String, Bind)? {
        guard let year = soleMatch(#"\d{4}"#, q)?[0] else { return nil }
        if let match = groups(#"^표(\d+)(?:에서|를보면|기준으로|의|에따르면)?\d{4}년([가-힣]+?)(전체학생|참여학생)(?:의|기준)?(?:1인당)?월평균([가-힣]+비)(?:가|는)?얼마[가-힣]*\??$"#, compact(q)) {
            let prefix = "<표" + match[1] + ">"
            let region = match[2], cohort = match[3], metric = "월평균 " + match[4]
            return (prefix, { page in
                let lines = page.lines
                guard let title = lines.filter({ $0.hasPrefix(prefix) }).soleLine,
                      title.hasSuffix("1인당 " + metric), let start = lines.firstIndex(of: title) else { return nil }
                let block = lines.dropFirst(start + 1).prefix { !Page.isHeading($0) }
                guard let unit = block.filter({ $0.hasPrefix("(단위:") }).soleLine,
                      let currency = groups(#"^\(단위: ([가-힣]*원)(?:, %)?\)$"#, unit)?[1],
                      let groupsLine = block.filter({ Set($0.split(separator: " ")) == ["전체학생", "참여학생"] }).soleLine,
                      let row = block.filter({ $0.hasPrefix(year + "년 ") }).soleLine,
                      let g = block.firstIndex(of: groupsLine), let r = block.firstIndex(of: row), g < r,
                      // A region can also occur in a definition below the data.
                      let labels = block[(g+1)..<r].filter({ $0.split(separator: " ").contains(Substring(region)) }).soleLine
                else { return nil }
                let names = labels.split(separator: " ")
                let half = names.count / 2
                let cohorts = groupsLine.split(separator: " ")
                let values = row.split(separator: " ").dropFirst().map(String.init)
                // Each repeated group has one leading aggregate. Require
                // both aggregates to be plausible means of their own group.
                let stride = half + 1
                guard cohorts.count == 2, names.count == half * 2, half >= 2,
                      names.prefix(half).elementsEqual(names.suffix(half)), Set(names.prefix(half)).count == half,
                      let i = names.prefix(half).firstIndex(of: Substring(region)),
                      let j = cohorts.firstIndex(of: Substring(cohort)), values.count == 2 * stride,
                      values.allSatisfy({ groups(#"^\d+(?:\.\d+)?$"#, $0) != nil }) else { return nil }
                let numbers = values.compactMap(Double.init)
                guard numbers.count == values.count else { return nil }
                for offset in [0, stride] {
                    let part = numbers[(offset+1)..<(offset+stride)]
                    let other = numbers[offset..<(offset+half)]
                    let last = numbers[offset+half]
                    guard part.contains(where: { $0 <= numbers[offset] }),
                          part.contains(where: { $0 >= numbers[offset] }),
                          other.allSatisfy({ $0 > last }) || other.allSatisfy({ $0 < last }) else { return nil }
                }
                let value = values[j * stride + 1 + i]
                return Proof(summary: "\(year)년 \(region) \(cohort) 1인당 \(metric) \(value)\(currency)",
                             anchors: [title, unit, groupsLine, labels, row])
            })
        }
        guard groups(#"\bus\b"#, q) != nil, let imports = soleMatch(#"\bimports? for consumption\b"#, q) else { return nil }
        return ("Imports for consumption", { page in
            let lines = page.lines
            guard let title = lines.prefix(3).filter({
                $0.count > 2 && $0.uppercased() == $0 && groups("^[A-Z -]+$", $0) != nil
            }).soleLine, let units = lines.filter({ $0 == "(Data in metric tons unless otherwise specified)" }).soleLine,
                  let heading = lines.filter({ $0.hasPrefix("Salient Statistics—United States: ") }).soleLine,
                  let start = lines.firstIndex(of: heading) else { return nil }
            var rest = q
            for field in [title.lowercased(), imports[0], year] {
                let pattern = #"\b"# + NSRegularExpression.escapedPattern(for: field) + #"\b"#
                guard soleMatch(pattern, rest) != nil else { return nil }
                rest = rest.replacingOccurrences(of: pattern, with: " ", options: .regularExpression)
            }
            let words = Set("in for of what were the us how many metric tons did".split(separator: " "))
            guard rest.split(whereSeparator: { $0.isWhitespace || ",?".contains($0) }).allSatisfy(words.contains) else { return nil }
            let years = heading.split(separator: ":").last?.split(separator: " ").map(String.init) ?? []
            let raw = years.map { $0.hasSuffix("e") ? String($0.dropLast()) : $0 }
            guard years.count >= 2, raw.allSatisfy({ groups(#"^\d{4}$"#, $0) != nil }),
                  zip(raw, raw.dropFirst()).allSatisfy({ $0 < $1 }), let column = years.firstIndex(of: year),
                  let row = lines.dropFirst(start+1).prefix(while: { !$0.contains(":") && !Page.isHeading($0) })
                    .filter({ $0.hasPrefix("Imports for consumption ") }).soleLine else { return nil }
            let cells = row.split(separator: " ").dropFirst(3).map(String.init)
            guard cells.count == years.count,
                  cells.allSatisfy({ groups(#"^(?:\d{1,3}(?:,\d{3})+|\d{1,3})$"#, $0) != nil }) else { return nil }
            return Proof(summary: "\(title) · United States · Imports for consumption (\(year)) \(cells[column]) metric tons",
                         anchors: [title, units, heading, row])
        })
    }

    static func report(_ q: String) -> (String, Bind)? {
        let k = compact(q)
        if k.contains("일러두기"), k.contains("포함"), !k.contains("얼마"),
           let request = groups(#"일러두기(?:를 보면|에 따르면|에서)?\s+([a-z가-힣]+(?: [가-힣]+)?비)(?:도|는|가|를) ([가-힣]+비)(?:에|의)"#, q) {
            let item = compact(request[1]), field = request[2]
            return (field, { page in
                guard compact(page.text).hasPrefix("일러두기"),
                      let clause = soleMatch(#"다만, ([^□○.]{1,150}?) 등은 ("# + field + #" 범위에 포함되지 않으며 별도 항목으로 구분함)"#, page.text),
                      clause[1].components(separatedBy: ",").map(compact).contains(item),
                      let line = page.lines.first(where: { compact($0).contains(item) }) else { return nil }
                return Proof(summary: clause[0], anchors: [line, clause[2]])
            })
        }
        if let field = soleMatch(#"주당([가-힣]{0,12}?)참여시간"#, k)?[1],
           groups("집계|대상|학생까지|학생도포함", k) != nil,
           let year = soleMatch(#"(\d{4}년)"#, k)?[1],
           let school = soleMatch(#"(초등|중|고등)학생"#, k)?[1],
           groups("중앙값|주말|평일|남학생|여학생|학년|증감|지역|만의|참여자|비교|참여율|최대|최소|제외|과목|중에서|수도권", k) == nil {
            let table = soleMatch(#"표(\d+)"#, k)?[1]
            guard table != nil || (!field.isEmpty && !k.contains("표")) else { return nil }
            let prefix = table.map { "<표" + $0 + ">" } ?? "<표"
            return (prefix, { page in
                let subject = school + "학교"
                // Bind one of two equally sized column groups with an
                // unlabeled total preceding each repeated set of categories.
                guard let header = page.lines.filter({
                    $0.hasPrefix(prefix) && $0.contains("주당 참여시간") && (field.isEmpty || compact($0).contains(field))
                }).soleLine,
                      let start = page.lines.firstIndex(of: header) else { return nil }
                let block = page.lines.dropFirst(start + 1).prefix { !Page.isHeading($0) }
                guard let categories = block.filter({ $0.contains(subject) }).soleLine,
                      let row = block.filter({ $0.hasPrefix(year + " ") }).soleLine,
                      let note = block.filter({ $0.hasPrefix("※") && $0.contains("참여시간") && $0.contains("대상") }).soleLine,
                      let metrics = block.filter({ $0.hasSuffix("주당 참여시간") && $0.contains("참여율") }).soleLine,
                      let explanation = page.lines.prefix(start).last(where: { $0.contains("주당 참여시간은") && $0.contains(subject) }) else { return nil }
                let names = categories.split(separator: " ").map(String.init)
                let n = names.count / 2
                let cells = row.split(separator: " ").dropFirst().map(String.init)
                guard names.count == n * 2, names.prefix(n).elementsEqual(names.suffix(n)),
                      Set(names.prefix(n)).count == n, cells.count == 2 * (n + 1),
                      let i = names.prefix(n).firstIndex(of: subject),
                      cells.allSatisfy({ Double($0) != nil }) else { return nil }
                let duration = cells[n + 2 + i] + "시간"
                guard explanation.contains(subject + " " + duration) else { return nil }
                return Proof(summary: year + " " + subject + " 주당 참여시간 " + duration + ". " + note,
                             anchors: [header, metrics, categories, row, note, explanation])
            })
        }
        return production(q)
    }

    // Bind a two-year production series followed by a separate reserves
    // column. Resolve the subject and region from the document, not from a
    // list of commodities or one particular ordering of the question.
    static func production(_ q: String) -> (String, Bind)? {
        guard let measure = soleMatch(#"\b[a-z]+ production\b"#, q)?[0] else { return nil }
        let year = soleMatch(#"\b\d{4}\b"#, q)?[0]
        let code = soleMatch(#"\b(?:does|is|means?) ([a-z]{1,2}) (?:mean|in|for|used)\b"#, q)?[1]
        guard (year != nil && groups(#"\bestimate[ds]?\b"#, q) != nil) != (code != nil) else { return nil }
        return (measure, { page in
            let lines = page.lines
            guard let title = lines.prefix(3).filter({
                $0 == $0.uppercased() && $0.count >= 2 && q.contains($0.lowercased())
            }).soleLine,
                  let header = lines.filter({ groups("^" + measure + #" Reserves\d*$"#, $0) != nil }).soleLine,
                  let i = lines.firstIndex(of: header), i + 2 < lines.count,
                  let years = groups(#"^(\d{4}) (\d{4})([a-z])(?: \([^)]+\))?$"#, lines[i+1]),
                  years[1] < years[2],
                  let legend = lines.filter({ $0.hasPrefix(years[3] + "Estimated.") }).soleLine
            else { return nil }
            let rows = lines.dropFirst(i+2).prefix(while: {
                !$0.hasPrefix("World total") && !$0.contains(":") && !Page.isHeading($0)
            })
            let matching = rows.compactMap { row -> [String]? in
                guard let cells = groups(#"^([a-z -]+?) (\S+) (\S+) (\S+)$"#, row),
                      q.contains(cells[1].lowercased()) else { return nil }
                return cells
            }
            guard matching.count == 1, let cells = matching.first else { return nil }
            // Do not drop extra regions, time ranges, or qualifiers such as
            // monthly, percentage, reserves, domestic or revised.
            let fields = [title.lowercased(), cells[1].lowercased(), measure, year ?? code ?? ""]
            var rest = q
            for field in fields {
                let pattern = #"\b"# + NSRegularExpression.escapedPattern(for: field) + #"\b"#
                guard soleMatch(pattern, rest) != nil else { return nil }
                rest = rest.replacingOccurrences(of: pattern, with: " ", options: .regularExpression)
            }
            rest = rest.replacingOccurrences(of: #"\bestimate or (?:a )?final (?:count|figure|value)\b"#,
                                             with: "estimate", options: .regularExpression)
            let allowed: Set<String> = ["a", "an", "the", "in", "for", "what", "was", "is", "it", "that",
                "table", "figure", "value", "and", "estimate", "estimated", "does", "mean", "zero",
                "of", "from", "show", "give", "column", "which", "how", "much", "s", "report"]
            guard rest.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
                .allSatisfy({ allowed.contains(String($0)) }) else { return nil }
            let anchors = [title, header, lines[i+1], cells[0], legend]
            let label = title + " · " + cells[1] + " · " + header.prefix(measure.count)
            if let code {
                guard cells[2].lowercased() == code, cells[3] == cells[2],
                      let definition = soleMatch(#"(?:^|\. )("# + code + #" [A-Z][^.]{1,110}\.)"#, legend)
                else { return nil }
                let zero = groups(#"(?:^|\. )(\S+ Zero\.)"#, legend)?[1]
                guard !q.contains("zero") || zero != nil else { return nil }
                return Proof(summary: label + ": " + definition[1] + (zero.map { " " + $0 } ?? ""), anchors: anchors)
            }
            guard year == years[2], !q.contains("zero"),
                  groups(#"^(?:\d{1,3}(?:,\d{3})+|\d{1,6})$"#, cells[3]) != nil else { return nil }
            return Proof(summary: label + " (" + years[2] + years[3] + ", estimated): " + cells[3], anchors: anchors)
        })
    }
}

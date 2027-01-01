import Foundation

// A TXT location is a range of normalized source lines, never a synthetic PDF page.
nonisolated enum PlainTextImportAdapter {
    static let maxSourceBytes = 16_000_000
    static let targetChunkCharacters = 900
    static let maxLineCharacters = 8_000
    static let maxLineBytes = 32_000
    static let maxChunkBytes = 32_000
    static let maxLineCount = 100_000
    static let maxChunkCount = 20_000

    static func decode(_ data: Data) throws -> [String] {
        try Task.checkCancellation()
        guard data.count <= maxSourceBytes else { throw ImportFailure.contentLimit }
        guard var text = String(data: data, encoding: .utf8) else {
            throw ImportFailure.invalidTextEncoding
        }
        try Task.checkCancellation()
        // SQLite's text binding uses a NUL terminator; accepting NUL could index a silent prefix.
        guard !text.utf8.contains(0) else { throw ImportFailure.invalidTextContent }
        if text.first == "\u{FEFF}" { text.removeFirst() }
        // Normalize CR and CRLF line endings in one scalar scan, and
        // only when a CR is present: the two `replacingOccurrences`
        // passes copied the whole file (up to the 16 MB ceiling)
        // twice even for LF-only text, which needs no copy at all.
        // A CR becomes one LF and swallows a following LF, exactly
        // the CRLF-then-CR replacement order.
        if text.unicodeScalars.contains("\r") {
            var normalized = ""
            normalized.reserveCapacity(text.utf8.count)
            var iterator = text.unicodeScalars.makeIterator()
            var pending = iterator.next()
            var scanned = 0
            while let scalar = pending {
                scanned += 1
                if scanned.isMultiple(of: 8_192) { try Task.checkCancellation() }
                pending = iterator.next()
                if scalar == "\r" {
                    normalized.unicodeScalars.append("\n")
                    if pending == "\n" { pending = iterator.next() }
                } else {
                    normalized.unicodeScalars.append(scalar)
                }
            }
            text = normalized
        }
        try Task.checkCancellation()
        // Emptiness is a scalar scan stopping at the first readable
        // scalar, not a trimmed copy of a file that may run to the
        // 16 MB ceiling: a trimmed form is empty exactly when every
        // scalar is in the trim set.
        guard !isBlankText(text, in: .whitespacesAndNewlines) else {
            throw ImportFailure.empty
        }
        // Bound line allocation before splitting a file consisting mostly of newlines.
        var lineCount = 1
        for (offset, byte) in text.utf8.enumerated() {
            if offset.isMultiple(of: 8_192) { try Task.checkCancellation() }
            if byte == 10 {
                lineCount += 1
                guard lineCount <= maxLineCount else { throw ImportFailure.contentLimit }
            }
        }
        try Task.checkCancellation()
        let lines = text.components(separatedBy: "\n")
        for (offset, line) in lines.enumerated() {
            if offset.isMultiple(of: 128) { try Task.checkCancellation() }
            guard line.count <= maxLineCharacters, line.utf8.count <= maxLineBytes else {
                throw ImportFailure.contentLimit
            }
        }
        try Task.checkCancellation()
        return lines
    }

    static func chunks(_ data: Data, startingOrdinal: Int = 0) throws -> [ImportedDocumentChunkPayload] {
        try Task.checkCancellation()
        guard startingOrdinal >= 0, startingOrdinal <= maxChunkCount else {
            throw ImportFailure.contentLimit
        }
        let lines = try decode(data)
        var result: [ImportedDocumentChunkPayload] = []
        var pending: [String] = []
        var firstLine = 1
        var characterCount = 0
        var byteCount = 0
        var consecutiveBlankLines = 0
        var pendingHasContent = false
        var hasTextualContent = false

        func appendPending() throws {
            guard !pending.isEmpty else { return }
            if pendingHasContent {
                guard startingOrdinal + result.count < maxChunkCount else { throw ImportFailure.contentLimit }
                let body = pending.joined(separator: "\n")
                let lastLine = firstLine + pending.count - 1
                // The first line with readable display text titles the
                // chunk: a raw 42-character prefix of an indented line
                // is blank padding, and a line of bidirectional
                // controls alone must not head the snippet.
                let title = pending.lazy
                    .compactMap { DocumentImportService.displayTitle($0, maxCharacters: 42) }
                    .first
                    .map { cleaned in
                        let head = cleaned.prefix(42)
                        return head.last == " " ? String(head.dropLast()) : String(head)
                    } ?? "줄 \(firstLine)–\(lastLine)"
                result.append(ImportedDocumentChunkPayload(
                    pageNumber: 0, ordinal: startingOrdinal + result.count,
                    title: title, body: body, normalizedText: SearchTextNormalizer.normalize(body),
                    sourceLineStart: firstLine, sourceLineEnd: lastLine
                ))
            }
            // Oversized whitespace-only spans stay in the original, never as empty index rows.
            pending.removeAll(keepingCapacity: true)
            characterCount = 0
            byteCount = 0
            consecutiveBlankLines = 0
            pendingHasContent = false
        }

        for (offset, line) in lines.enumerated() {
            if offset.isMultiple(of: 128) { try Task.checkCancellation() }
            let isBlank = isBlankText(line, in: .whitespaces)
            if !hasTextualContent && !isBlank {
                hasTextualContent = line.unicodeScalars.contains { scalar in
                    switch scalar.properties.generalCategory {
                    case .control, .format, .spaceSeparator, .lineSeparator, .paragraphSeparator: false
                    // A decoder replacement or an embedded-object placeholder
                    // is not evidence that any source text survived extraction.
                    // Never strip either from an otherwise readable passage.
                    default: scalar != "\u{FFFD}" && scalar != "\u{FFFC}"
                        && !scalar.properties.isDefaultIgnorableCodePoint
                    }
                }
            }
            // Keep the full blank run with its preceding section, then start at the next content line.
            if !isBlank && consecutiveBlankLines >= 2 && pendingHasContent { try appendPending() }
            let nextCount = characterCount + (pending.isEmpty ? 0 : 1) + line.count
            let nextBytes = byteCount + (pending.isEmpty ? 0 : 1) + line.utf8.count
            if !pending.isEmpty && (nextCount > targetChunkCharacters || nextBytes > maxChunkBytes) {
                try appendPending()
            }
            if pending.isEmpty { firstLine = offset + 1 }
            characterCount += (pending.isEmpty ? 0 : 1) + line.count
            byteCount += (pending.isEmpty ? 0 : 1) + line.utf8.count
            pending.append(line)
            consecutiveBlankLines = isBlank ? consecutiveBlankLines + 1 : 0
            pendingHasContent = pendingHasContent || !isBlank
        }
        try Task.checkCancellation()
        // Reject only documents without content. Preserve these scalars in real
        // passages: they can determine the spelling or display of a citation.
        guard hasTextualContent else { throw ImportFailure.empty }
        try appendPending()
        try Task.checkCancellation()
        return result
    }

    /// The chunk title checkpoints written before display-title
    /// normalization carry: the raw 42-character prefix of the first
    /// non-blank line. Resume reconciliation accepts it alongside
    /// the current title so an in-flight import is not stranded as
    /// a damaged checkpoint by the title change alone.
    static func legacyChunkTitle(for chunk: ImportedDocumentChunkPayload) -> String {
        // Scan line ranges in place instead of splitting the whole
        // body into an array of lines (and trimming each) to find
        // the first non-blank one: a checkpoint body has no size
        // bound here, and the title needs only that line's prefix.
        // The newline is matched as a scalar, as
        // `components(separatedBy:)` matched it, so a CRLF body
        // still splits after the CR.
        let scalars = chunk.body.unicodeScalars
        var start = scalars.startIndex
        while true {
            var end = start
            while end < scalars.endIndex, scalars[end] != "\n" {
                end = scalars.index(after: end)
            }
            let line = chunk.body[start..<end]
            if !isBlankText(line, in: .whitespaces) {
                return String(line.prefix(42))
            }
            guard end < scalars.endIndex else { break }
            start = scalars.index(after: end)
        }
        return "줄 \(chunk.sourceLineStart ?? 1)–\(chunk.sourceLineEnd ?? 1)"
    }

    /// Whether trimming `text` in `set` would leave nothing, decided
    /// by a scalar scan that stops at the first scalar outside the
    /// set instead of materializing the trimmed copy.
    private static func isBlankText(_ text: some StringProtocol,
                                    in set: CharacterSet) -> Bool {
        !text.unicodeScalars.contains { !set.contains($0) }
    }
}

import Foundation

nonisolated struct OriginalTextRequest: Identifiable, Sendable {
    let id = UUID()
    let documentID: UUID
    let chunkID: UUID
    let title: String
    let storedFilename: String
    let lineStart: Int
    let lineEnd: Int
    let expectedBody: String

    init(document: UserDocument, chunk: DocumentChunk) {
        documentID = document.id
        chunkID = chunk.id
        title = document.title
        storedFilename = document.storedFilename
        lineStart = chunk.sourceLineStart ?? 0
        lineEnd = chunk.sourceLineEnd ?? 0
        expectedBody = chunk.body
    }
}

nonisolated enum OriginalTextError: Error { case sourceChanged, unavailable }

nonisolated enum OriginalTextService {
    static func source(for chunkID: UUID, chunks: [DocumentChunk],
                       documents: [UserDocument]) -> OriginalTextRequest? {
        guard let chunk = chunks.first(where: { $0.id == chunkID }),
              chunk.sourceLineRange != nil,
              let document = documents.first(where: { $0.id == chunk.documentID }),
              document.isPlainText, document.storedFilename.hasSuffix(".txt") else { return nil }
        return OriginalTextRequest(document: document, chunk: chunk)
    }

    static func isCurrent(_ source: OriginalTextRequest, documents: [UserDocument],
                          chunks: [DocumentChunk]) -> Bool {
        // Resolve identity the way `source(for:)` does: the first
        // occurrence of an ID is the document/chunk, and later repeats
        // are ignored. A contains-check let a stale request stay
        // current when a repeated ID's first copy already pointed at
        // another stored file or body and only a later repeat still
        // matched the request.
        guard let document = documents.first(where: { $0.id == source.documentID }),
              document.isPlainText, document.storedFilename == source.storedFilename,
              let chunk = chunks.first(where: { $0.id == source.chunkID }) else { return false }
        // Byte-exact, not String equality: canonically equivalent
        // bodies (composed vs decomposed) are different stored text,
        // and the utf8 views compare without copying either body
        // into Data first.
        return chunk.documentID == source.documentID
            && chunk.pageNumber == 0 && chunk.sourceLineStart == source.lineStart
            && chunk.sourceLineEnd == source.lineEnd
            && chunk.body.utf8.elementsEqual(source.expectedBody.utf8)
    }

    static func loadStored(_ source: OriginalTextRequest) throws -> [String] {
        let url = try DocumentImportService.storedDocumentURL(named: source.storedFilename)
        return try load(at: url, source: source)
    }

    // Synthetic-file verification can call this without touching application storage.
    static func load(at url: URL, source: OriginalTextRequest) throws -> [String] {
        try Task.checkCancellation()
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true,
              let size = values.fileSize, size <= PlainTextImportAdapter.maxSourceBytes else {
            throw OriginalTextError.unavailable
        }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var data = Data()
        while let part = try file.read(upToCount: 65_536), !part.isEmpty {
            try Task.checkCancellation()
            guard data.count + part.count <= PlainTextImportAdapter.maxSourceBytes else {
                throw OriginalTextError.unavailable
            }
            data.append(part)
        }
        return try lines(in: data, source: source)
    }

    static func lines(in data: Data, source: OriginalTextRequest) throws -> [String] {
        try Task.checkCancellation()
        let lines = try PlainTextImportAdapter.decode(data)
        guard source.lineStart > 0, source.lineEnd >= source.lineStart, source.lineEnd <= lines.count,
              storedLinesMatch(lines[(source.lineStart - 1)..<source.lineEnd],
                               expectedBody: source.expectedBody) else {
            throw OriginalTextError.sourceChanged
        }
        try Task.checkCancellation()
        return lines
    }

    /// Whether the stored lines, joined by LF, are byte-exactly the
    /// expected body, decided by walking both sides once instead of
    /// joining the slice into a copy first: the range can span the
    /// whole file (up to the 16 MB ceiling), and the expected body
    /// has no size bound here. Byte-exact, as in `isCurrent`:
    /// composed and decomposed forms are different stored text, and
    /// a trailing LF in the expected body matches only a final
    /// empty line in the range, exactly as the joined form did.
    private static func storedLinesMatch(_ lines: ArraySlice<String>,
                                         expectedBody: String) -> Bool {
        var expected = expectedBody.utf8.makeIterator()
        for (offset, line) in lines.enumerated() {
            if offset > 0, expected.next() != 10 { return false }
            for byte in line.utf8 {
                guard expected.next() == byte else { return false }
            }
        }
        return expected.next() == nil
    }
}

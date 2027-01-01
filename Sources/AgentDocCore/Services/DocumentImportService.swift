import Foundation
import PDFKit

nonisolated struct ImportedDocumentChunkPayload: Codable, Sendable {
    let pageNumber: Int
    let ordinal: Int
    let title: String
    let body: String
    let normalizedText: String
    var sourceLineStart: Int? = nil
    var sourceLineEnd: Int? = nil
}

struct ImportedDocumentPayload: Sendable {
    let title: String
    let storedFilename: String
    let pageCount: Int
    let hasSearchableText: Bool
    let category: AgentDocDocumentCategory
    let processingState: DocumentProcessingState
    let note: String
    let chunks: [ImportedDocumentChunkPayload]
}

enum DocumentImportError: LocalizedError {
    case noFileSelected
    case inaccessibleFile
    case unsupportedPDF
    case cannotPrepareStorage
    case copyFailed
    case fileTooLarge
    case invalidPDF
    case lockedPDF
    case tooManyPages

    var errorDescription: String? {
        switch self {
        case .noFileSelected:
            "가져올 파일을 선택하지 못했습니다."
        case .inaccessibleFile:
            "선택한 파일에 접근할 수 없습니다."
        case .unsupportedPDF:
            "현재는 PDF 문서만 가져올 수 있습니다."
        case .cannotPrepareStorage:
            "앱 내부 문서 보관 공간을 준비하지 못했습니다."
        case .copyFailed:
            "선택한 PDF를 앱 보관함으로 복사하지 못했습니다."
        case .fileTooLarge:
            "PDF 파일이 너무 큽니다."
        case .invalidPDF:
            "PDF 파일을 읽을 수 없습니다. 손상되었거나 PDF가 아닌 파일입니다."
        case .lockedPDF:
            "암호로 잠긴 PDF는 가져올 수 없습니다."
        case .tooManyPages:
            "PDF 페이지 수가 너무 많습니다."
        }
    }
}

nonisolated enum DocumentImportService {
    private struct PDFTextInspection {
        let hasSearchableText: Bool
        let sampledPageCount: Int
        let pagesWithText: Int
        let longestTextLength: Int
    }

    private static let maxChunkCount = 1_200
    private static let minChunkCharacters = 24
    private static let maxChunkCharacters = 900
    private static let searchableTextThreshold = 20

    // Short specification lines can be the entire text layer. Keep a
    // label followed by a quantity and unit, but skip bare page numbers.
    private static func isShortMeasurement(_ text: String) -> Bool {
        text.count < minChunkCharacters &&
            text.range(of: #"[a-zA-Z가-힣]{2}.*[0-9]\s*[a-zA-Z가-힣%]"#, options: .regularExpression) != nil
    }

    static func importPDF(from sourceURL: URL) throws -> ImportedDocumentPayload {
        try importPDF(from: sourceURL, persistentID: nil)
    }

    static func importPDF(from sourceURL: URL, persistentID: UUID?,
                          persistentStore: PersistentDocumentStore? = nil,
                          onIncompleteCopy: () -> Void = {}) throws -> ImportedDocumentPayload {
        let didAccess = sourceURL.startAccessingSecurityScopedResource()
        defer {
            if didAccess {
                sourceURL.stopAccessingSecurityScopedResource()
            }
        }

        guard sourceURL.pathExtension.lowercased() == "pdf" else {
            throw DocumentImportError.unsupportedPDF
        }

        // PDFKit can read through a symbolic link, but copyItem copies the
        // link itself. Reject it before parsing or reserving a private copy.
        // Read fresh path attributes even when a caller reuses a URL.
        guard sourceURL.isFileURL,
              let attributes = try? FileManager.default.attributesOfItem(atPath: sourceURL.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let fileSize = (attributes[.size] as? NSNumber)?.intValue else {
            throw DocumentImportError.inaccessibleFile
        }
        guard fileSize <= AgentDocLibraryLimits.maxPDFBytes else {
            throw DocumentImportError.fileTooLarge
        }

        guard let document = PDFDocument(url: sourceURL) else {
            throw DocumentImportError.invalidPDF
        }
        guard !document.isLocked else {
            throw DocumentImportError.lockedPDF
        }
        guard document.pageCount > 0 else {
            throw DocumentImportError.invalidPDF
        }
        guard document.pageCount <= AgentDocLibraryLimits.maxPDFPages else {
            throw DocumentImportError.tooManyPages
        }

        let destinationDirectory = try importedDocumentsDirectory()
        let storedFilename = persistentID.map { PersistentDocumentStore.filename($0, text: false) } ?? UUID().uuidString + ".pdf"
        let destinationURL = destinationDirectory.appendingPathComponent(storedFilename)

        try persistentStore?.beginPDFCopy(storedFilename, source: sourceURL)
        do {
            try FileManager.default.copyItem(at: sourceURL, to: destinationURL)
        } catch {
            throw DocumentImportError.copyFailed
        }

        // Only offer a retry after this import actually created the copy.
        // Keep the original extraction error (including cancellation).
        func rollbackCopy() {
            if let persistentStore {
                do { try persistentStore.discardIncompleteCopy(storedFilename) }
                catch { onIncompleteCopy() }
            } else {
                try? FileManager.default.removeItem(at: destinationURL)
            }
        }

        // The source can grow between the size check and the copy;
        // the stored file is what later paths read, so it is the one
        // that must satisfy the limit.
        let copiedSize = (try? destinationURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
        guard let copiedSize, copiedSize <= AgentDocLibraryLimits.maxPDFBytes else {
            rollbackCopy()
            throw DocumentImportError.fileTooLarge
        }

        let title = sourceURL.deletingPathExtension().lastPathComponent
        do {
            // Build the payload from the stored copy, not the source
            // document validated above: the source can change between
            // validation and copying, and the chunks must describe
            // the original that citations will reopen, not a version
            // of the file that may no longer be what was stored.
            return try payload(
                fromStoredCopyAt: destinationURL,
                title: title,
                storedFilename: storedFilename
            )
        } catch {
            // A copy that cannot be read back must not stay behind
            // as an original no document references.
            rollbackCopy()
            throw error
        }
    }

    // Re-extract from the exact snapshot the persistent store checked.
    // Reopening the path here could parse a different revision.
    static func reprocessStoredPDF(bytes: Data, storedFilename: String, title: String) throws -> ImportedDocumentPayload {
        try Task.checkCancellation()
        guard bytes.count <= AgentDocLibraryLimits.maxPDFBytes else { throw DocumentImportError.fileTooLarge }
        return try payload(document: PDFDocument(data: bytes), title: title, storedFilename: storedFilename)
    }

    /// Loads a stored PDF copy and builds its payload, applying the
    /// same validity, lock, and page-count gates as import. Both the
    /// import path (on the copy it just made) and reprocessing go
    /// through here, so the payload always describes the stored
    /// original rather than a source file that may have changed.
    /// Internal so tests can pin it against synthetic files.
    static func payload(
        fromStoredCopyAt url: URL,
        title: String,
        storedFilename: String
    ) throws -> ImportedDocumentPayload {
        try payload(document: PDFDocument(url: url), title: title, storedFilename: storedFilename)
    }

    private static func payload(document: PDFDocument?, title: String, storedFilename: String) throws -> ImportedDocumentPayload {
        guard let document else {
            throw DocumentImportError.invalidPDF
        }
        guard !document.isLocked else {
            throw DocumentImportError.lockedPDF
        }
        guard document.pageCount > 0 else {
            throw DocumentImportError.invalidPDF
        }
        guard document.pageCount <= AgentDocLibraryLimits.maxPDFPages else {
            throw DocumentImportError.tooManyPages
        }
        return try buildPayload(from: document, title: title, storedFilename: storedFilename)
    }

    static func removeStoredFile(named storedFilename: String) {
        try? deleteStoredFile(named: storedFilename)
    }

    /// Writes a plain-text original into stored documents under a
    /// caller-generated name. The name must not already exist:
    /// overwriting another document's original would silently
    /// change what its chunks cite.
    static func writeStoredText(_ data: Data, named storedFilename: String) throws {
        try validateStoredFilename(storedFilename)
        let directory = try importedDocumentsDirectory()
        let targetURL = directory.appendingPathComponent(storedFilename)
        try validateStoredURL(targetURL, directory: directory)
        guard !FileManager.default.fileExists(atPath: targetURL.path) else {
            throw DocumentImportError.copyFailed
        }
        do {
            try data.write(to: targetURL, options: .atomic)
        } catch {
            throw DocumentImportError.copyFailed
        }
    }

    static func deleteStoredFile(named storedFilename: String) throws {
        try validateStoredFilename(storedFilename)
        let directory = try importedDocumentsDirectory()
        let targetURL = directory.appendingPathComponent(storedFilename)
        try validateStoredURL(targetURL, directory: directory)

        guard FileManager.default.fileExists(atPath: targetURL.path) else {
            return
        }

        try FileManager.default.removeItem(at: targetURL)
    }

    static func storedFileExists(named storedFilename: String) -> Bool {
        guard (try? validateStoredFilename(storedFilename)) != nil,
              let directory = try? importedDocumentsDirectory() else {
            return false
        }

        let targetURL = directory.appendingPathComponent(storedFilename)
        guard (try? validateStoredURL(targetURL, directory: directory)) != nil else { return false }
        return FileManager.default.fileExists(atPath: targetURL.path)
    }

    static func storedDocumentURL(named storedFilename: String) throws -> URL {
        try validateStoredFilename(storedFilename)
        let directory = try importedDocumentsDirectory()
        let url = directory.appendingPathComponent(storedFilename)
        try validateStoredURL(url, directory: directory)

        guard FileManager.default.fileExists(atPath: url.path) else {
            throw DocumentImportError.inaccessibleFile
        }

        return url
    }

    private static func validateStoredFilename(_ name: String) throws {
        guard !name.isEmpty, name == (name as NSString).lastPathComponent,
              name != ".", name != "..",
              ["pdf", "txt"].contains((name as NSString).pathExtension.lowercased()) else {
            throw DocumentImportError.inaccessibleFile
        }
    }

    private static func validateStoredURL(_ url: URL, directory: URL) throws {
        guard url.resolvingSymlinksInPath().deletingLastPathComponent().path == directory.resolvingSymlinksInPath().path else {
            throw DocumentImportError.inaccessibleFile
        }
        if FileManager.default.fileExists(atPath: url.path) {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true else {
                throw DocumentImportError.inaccessibleFile
            }
        }
    }

    static func importedDocumentsDirectory() throws -> URL {
        guard let appSupportDirectory = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first else {
            throw DocumentImportError.cannotPrepareStorage
        }

        let directory = appSupportDirectory.appendingPathComponent(
            "ImportedDocuments",
            isDirectory: true
        )

        do {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: nil
            )
            // Checking a child's resolved parent against the resolved storage
            // root alone would also authorize a redirected root on deletion.
            let attributes = try FileManager.default.attributesOfItem(atPath: directory.path)
            guard attributes[.type] as? FileAttributeType == .typeDirectory else {
                throw DocumentImportError.cannotPrepareStorage
            }
        } catch {
            throw DocumentImportError.cannotPrepareStorage
        }

        return directory
    }

    /// The title a PDF payload carries, whatever the caller passed.
    /// At import the title is the source filename's stem, which the
    /// filesystem allows to be blank, whitespace-only, longer than
    /// the facade's title limit (a 251-character ASCII stem), or to
    /// carry newlines and bidirectional controls that would spoof
    /// how the title displays; reprocessing passes a stored title
    /// that may predate these rules. `importText` display-normalizes
    /// its explicit title the same way, so a PDF must not store a
    /// raw one either: whitespace and
    /// control runs collapse to one space, bidirectional controls
    /// are dropped, the result is capped at the facade limit, and
    /// an empty result falls back to a placeholder instead of a
    /// blank document. Scanning stops once enough scalars for the
    /// capped title are collected, so a pathological stored title
    /// is not materialized whole.
    static func normalizedDocumentTitle(_ raw: String) -> String {
        guard let cleaned = displayTitle(
            raw, maxCharacters: AgentDocLibraryLimits.maxTitleCharacters
        ) else { return "제목 없는 문서" }
        let capped = cleaned.prefix(AgentDocLibraryLimits.maxTitleCharacters)
        return capped.last == " " ? String(capped.dropLast()) : String(capped)
    }

    /// A title as it may be displayed, or nil when nothing readable
    /// remains: whitespace and control runs collapse to one space and
    /// bidirectional controls are dropped, so a title cannot be blank
    /// padding or reorder how it renders. At most one character past
    /// `maxCharacters` is returned, so callers can tell truncation
    /// from an exact fit; scanning stops once enough scalars for
    /// that are collected, so a pathological title is not
    /// materialized whole. Document titles and chunk titles share
    /// this: a chunk title is shown as a snippet heading and indexed
    /// in the FTS title column exactly as a document title is.
    static func displayTitle(_ raw: String, maxCharacters: Int) -> String? {
        // Bidirectional embedding/override/isolate controls and
        // directional marks: format characters, not Cc controls,
        // so CharacterSet.controlCharacters does not cover them.
        let bidirectionalControls: Set<Unicode.Scalar> = [
            "\u{061C}", "\u{200E}", "\u{200F}",
            "\u{202A}", "\u{202B}", "\u{202C}", "\u{202D}", "\u{202E}",
            "\u{2066}", "\u{2067}", "\u{2068}", "\u{2069}",
        ]
        var cleaned = ""
        var appendedScalars = 0
        var pendingSpace = false
        for scalar in raw.unicodeScalars {
            if bidirectionalControls.contains(scalar) {
                continue
            }
            if CharacterSet.whitespacesAndNewlines.contains(scalar)
                || CharacterSet.controlCharacters.contains(scalar) {
                pendingSpace = !cleaned.isEmpty
                continue
            }
            if pendingSpace {
                cleaned.append(" ")
                appendedScalars += 1
                pendingSpace = false
            }
            cleaned.unicodeScalars.append(scalar)
            appendedScalars += 1
            // One grapheme can hold many scalars, so collect well
            // past the character cap before truncating by character.
            if appendedScalars >= (maxCharacters + 1) * 8 {
                break
            }
        }
        guard !cleaned.isEmpty else { return nil }
        return String(cleaned.prefix(maxCharacters + 1))
    }

    private static func buildPayload(
        from document: PDFDocument,
        title rawTitle: String,
        storedFilename: String
    ) throws -> ImportedDocumentPayload {
        let title = normalizedDocumentTitle(rawTitle)
        let pageCount = max(document.pageCount, 1)
        let inspection = try inspectSearchableText(in: document)
        let category = AgentDocDocumentCategory.inferred(from: title)
        let chunks = inspection.hasSearchableText ? try extractChunks(from: document, documentTitle: title) : []
        let processingState: DocumentProcessingState = chunks.isEmpty ? .reviewNeeded : .ready
        let note = note(
            pageCount: pageCount,
            inspection: inspection,
            chunkCount: chunks.count,
            indexedPageCount: Set(chunks.map(\.pageNumber)).count,
            processingState: processingState
        )

        return ImportedDocumentPayload(
            title: title,
            storedFilename: storedFilename,
            pageCount: pageCount,
            hasSearchableText: inspection.hasSearchableText,
            category: category,
            processingState: processingState,
            note: note,
            chunks: chunks
        )
    }

    private static func inspectSearchableText(in document: PDFDocument) throws -> PDFTextInspection {
        let indexes = inspectionPageIndexes(pageCount: document.pageCount)
        var pagesWithText = 0
        var longestTextLength = 0

        for index in indexes {
            try Task.checkCancellation()
            guard let page = document.page(at: index) else {
                continue
            }

            let text = page.string?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let normalizedLength = SearchTextNormalizer.normalize(text).count
            longestTextLength = max(longestTextLength, normalizedLength)

            if normalizedLength >= searchableTextThreshold || isShortMeasurement(text) {
                pagesWithText += 1
            }
        }

        return PDFTextInspection(
            hasSearchableText: pagesWithText > 0,
            sampledPageCount: indexes.count,
            pagesWithText: pagesWithText,
            longestTextLength: longestTextLength
        )
    }

    private static func inspectionPageIndexes(pageCount: Int) -> [Int] {
        guard pageCount > 0 else {
            return []
        }

        var indexes = Set<Int>()
        let leadingSampleCount = min(pageCount, 12)

        for index in 0..<leadingSampleCount {
            indexes.insert(index)
        }

        indexes.insert(max(pageCount / 2, 0))
        indexes.insert(pageCount - 1)

        return indexes
            .filter { $0 >= 0 && $0 < pageCount }
            .sorted()
    }

    private static func note(
        pageCount: Int,
        inspection: PDFTextInspection,
        chunkCount: Int,
        indexedPageCount: Int,
        processingState: DocumentProcessingState
    ) -> String {
        switch processingState {
        case .ready:
            // Report actual indexed coverage, not the text-layer sampling
            // result. A scanned page or one beyond the chunk cap cannot be
            // found through search even when other pages are ready.
            var summary = "\(indexedPageCount)/\(pageCount)페이지의 텍스트를 \(chunkCount)개 청크로 구조화했습니다."
            if indexedPageCount < pageCount {
                summary += " 나머지 페이지는 검색되지 않습니다. 원본에서 확인하세요."
            }
            if chunkCount >= maxChunkCount {
                summary += " 청크 한도에 도달해 일부 텍스트가 빠졌을 수 있습니다."
            }
            return summary
        case .reviewNeeded:
            if inspection.hasSearchableText {
                return "텍스트가 일부 감지됐지만 검색 가능한 문단을 만들지 못했습니다. 문서 상세에서 검토가 필요합니다."
            }

            return "\(pageCount)페이지 PDF를 가져왔지만 \(inspection.sampledPageCount)개 샘플 페이지에서 선택 가능한 텍스트가 거의 없어 OCR 검토가 필요합니다."
        case .structuring:
            return "문서를 구조화하는 중입니다."
        }
    }

    private static func extractChunks(
        from document: PDFDocument,
        documentTitle: String
    ) throws -> [ImportedDocumentChunkPayload] {
        var chunks: [ImportedDocumentChunkPayload] = []

        for pageIndex in 0..<document.pageCount {
            try Task.checkCancellation()
            guard chunks.count < maxChunkCount else {
                break
            }

            guard let pageText = document.page(at: pageIndex)?.string else {
                continue
            }

            let body = normalizeBody(pageText)
            guard body.count >= minChunkCharacters || isShortMeasurement(body) else {
                continue
            }

            let pageNumber = pageIndex + 1
            // Only the chunks that fit under the cap are ever kept, so
            // stop splitting there: one dense page must not materialize
            // every chunk it could produce before the cap is applied.
            let pageChunks = splitIntoChunks(
                body, maxCharacters: maxChunkCharacters,
                limit: maxChunkCount - chunks.count
            )

            for pageChunk in pageChunks {
                guard chunks.count < maxChunkCount else {
                    break
                }

                let ordinal = chunks.count
                chunks.append(
                    ImportedDocumentChunkPayload(
                        pageNumber: pageNumber,
                        ordinal: ordinal,
                        title: titleForChunk(pageChunk, pageNumber: pageNumber),
                        body: pageChunk,
                        normalizedText: SearchTextNormalizer.normalize(pageChunk)
                    )
                )
            }
        }

        return chunks
    }

    static func chunks(onPage text: String, pageNumber: Int, startingOrdinal: Int) -> [ImportedDocumentChunkPayload] {
        let body = normalizeBody(text)
        guard body.count >= minChunkCharacters || isShortMeasurement(body) else { return [] }
        return splitIntoChunks(body, maxCharacters: maxChunkCharacters).enumerated().map { offset, body in
            ImportedDocumentChunkPayload(
                pageNumber: pageNumber, ordinal: startingOrdinal + offset,
                title: titleForChunk(body, pageNumber: pageNumber), body: body,
                normalizedText: SearchTextNormalizer.normalize(body)
            )
        }
    }

    private static func normalizeBody(_ text: String) -> String {
        text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.isEmpty == false }
            .joined(separator: "\n")
    }

    // Internal (not private) so tests can pin the limit behaviour:
    // with a limit, the result is exactly the first `limit` chunks
    // the unlimited split would produce, and no more are built.
    static func splitIntoChunks(
        _ text: String,
        maxCharacters: Int,
        limit: Int = .max
    ) -> [String] {
        guard limit > 0 else { return [] }
        let paragraphs = text.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.isEmpty == false }

        var chunks: [String] = []
        var current = ""

        func flushCurrent() {
            let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty == false, chunks.count < limit {
                chunks.append(trimmed)
            }
            current = ""
        }

        for paragraph in paragraphs {
            guard chunks.count < limit else { return chunks }
            if paragraph.count > maxCharacters {
                flushCurrent()
                guard chunks.count < limit else { return chunks }
                chunks.append(contentsOf: splitLongText(
                    paragraph, maxCharacters: maxCharacters,
                    limit: limit - chunks.count
                ))
                continue
            }

            if current.isEmpty {
                current = paragraph
            } else if current.count + paragraph.count + 1 > maxCharacters {
                flushCurrent()
                current = paragraph
            } else {
                current += "\n" + paragraph
            }
        }

        flushCurrent()
        return chunks
    }

    private static func splitLongText(
        _ text: String,
        maxCharacters: Int,
        limit: Int = .max
    ) -> [String] {
        guard limit > 0 else { return [] }
        var chunks: [String] = []
        var current = ""

        for word in text.split(separator: " ") {
            guard chunks.count < limit else { return chunks }
            let nextWord = String(word)
            if nextWord.count > maxCharacters {
                if !current.isEmpty { chunks.append(current); current = "" }
                var remaining = nextWord[...]
                while !remaining.isEmpty, chunks.count < limit {
                    let end = remaining.index(remaining.startIndex, offsetBy: maxCharacters, limitedBy: remaining.endIndex) ?? remaining.endIndex
                    chunks.append(String(remaining[..<end]))
                    remaining = remaining[end...]
                }
                continue
            }
            if current.isEmpty {
                current = nextWord
            } else if current.count + nextWord.count + 1 > maxCharacters {
                chunks.append(current)
                current = nextWord
            } else {
                current += " " + nextWord
            }
        }

        if current.isEmpty == false, chunks.count < limit {
            chunks.append(current)
        }

        return chunks
    }

    private static func titleForChunk(_ body: String, pageNumber: Int) -> String {
        let inline = body.replacingOccurrences(of: "\n", with: " ")
        let firstSentence = inline.components(separatedBy: CharacterSet(charactersIn: ".。!?")).first ?? inline

        guard let cleaned = displayTitle(firstSentence, maxCharacters: 42) else {
            return "p.\(pageNumber) 주요 내용"
        }

        if cleaned.count > 42 {
            let head = cleaned.prefix(42)
            return (head.last == " " ? String(head.dropLast()) : String(head)) + "..."
        }

        return cleaned
    }

}

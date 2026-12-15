import XCTest
@testable import AgentDocCore

/// Public API input limits: invalid input must fail with a clear
/// `AgentDocLibraryError` before extraction or search work starts.
final class InputLimitTests: XCTestCase {
    @MainActor
    private func makeLibrary() -> (AgentDocLibrary, URL) {
        let indexURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentdoccore-limit-test-\(UUID().uuidString).sqlite")
        return (AgentDocLibrary(indexURL: indexURL), indexURL)
    }

    @MainActor
    func testImportTextRejectsEmptyTitleAndText() async {
        let (library, indexURL) = makeLibrary()
        defer { try? FileManager.default.removeItem(at: indexURL) }

        await XCTAssertThrowsErrorAsync(
            try await library.importText(title: "  ", text: "보증 기간은 2년입니다.")
        ) { XCTAssertEqual($0 as? AgentDocLibraryError, .emptyTitle) }

        await XCTAssertThrowsErrorAsync(
            try await library.importText(title: "메모", text: " \n ")
        ) { XCTAssertEqual($0 as? AgentDocLibraryError, .emptyText) }
    }

    @MainActor
    func testImportTextNormalizesDisplayTitle() async throws {
        let indexURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentdoccore-limit-test-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: indexURL) }
        // Stored originals are stubbed out: this pins the title the
        // document and its chunks carry, not file storage.
        let library = AgentDocLibrary(
            indexURL: indexURL,
            backend: RuleBasedIntelligenceBackend(),
            deleteStoredFile: { _ in },
            writeStoredText: { _, _ in }
        )

        // Trimming alone kept the internal newline/tab run and the
        // right-to-left override in the stored title, where they
        // break list layouts and spoof rendering order. The stored
        // title collapses the run and drops the override, like PDF
        // and chunk titles.
        let document = try await library.importText(
            title: "  보증\n\t안내\u{202E}문서  ",
            text: "보증 기간은 2년입니다."
        )
        XCTAssertEqual(document.title, "보증 안내문서")
        let documents = await library.documents
        XCTAssertEqual(documents.map(\.title), ["보증 안내문서"])

        // A title made only of bidirectional controls survives
        // trimming but has nothing readable to store: it is empty,
        // not a blank-looking document, and registers nothing.
        await XCTAssertThrowsErrorAsync(
            try await library.importText(
                title: "\u{202E}\u{2066}", text: "보증 기간은 2년입니다."
            )
        ) { XCTAssertEqual($0 as? AgentDocLibraryError, .emptyTitle) }
        let documentsAfter = await library.documents
        XCTAssertEqual(documentsAfter.count, 1)
    }

    @MainActor
    func testImportTextRejectsOversizedTitleAndText() async {
        let (library, indexURL) = makeLibrary()
        defer { try? FileManager.default.removeItem(at: indexURL) }

        let longTitle = String(repeating: "제", count: AgentDocLibraryLimits.maxTitleCharacters + 1)
        await XCTAssertThrowsErrorAsync(
            try await library.importText(title: longTitle, text: "본문")
        ) {
            XCTAssertEqual(
                $0 as? AgentDocLibraryError,
                .titleTooLong(limit: AgentDocLibraryLimits.maxTitleCharacters)
            )
        }

        let oversized = String(repeating: "a", count: AgentDocLibraryLimits.maxTextBytes + 1)
        await XCTAssertThrowsErrorAsync(
            try await library.importText(title: "메모", text: oversized)
        ) {
            XCTAssertEqual(
                $0 as? AgentDocLibraryError,
                .textTooLarge(limitBytes: AgentDocLibraryLimits.maxTextBytes)
            )
        }
    }

    @MainActor
    func testAskRejectsEmptyAndOversizedQuestion() async {
        let (library, indexURL) = makeLibrary()
        defer { try? FileManager.default.removeItem(at: indexURL) }

        await XCTAssertThrowsErrorAsync(try await library.ask("  ")) {
            XCTAssertEqual($0 as? AgentDocLibraryError, .emptyQuestion)
        }

        let longQuestion = String(
            repeating: "질", count: AgentDocLibraryLimits.maxQuestionCharacters + 1
        )
        await XCTAssertThrowsErrorAsync(try await library.ask(longQuestion)) {
            XCTAssertEqual(
                $0 as? AgentDocLibraryError,
                .questionTooLong(limit: AgentDocLibraryLimits.maxQuestionCharacters)
            )
        }
    }

    @MainActor
    func testAskProcessesTrimmedQuestionNotRawPadding() async throws {
        let (library, indexURL) = makeLibrary()
        defer { try? FileManager.default.removeItem(at: indexURL) }

        // Padding past the character limit must not reach query
        // rewrite (or a model backend's prompt): the limit measured
        // the trimmed question, so the trimmed question is processed.
        let padding = String(
            repeating: " ",
            count: AgentDocLibraryLimits.maxQuestionCharacters + 1
        )
        let result = try await library.ask(padding + "보증 기간은 몇 년인가요?" + padding)
        XCTAssertEqual(result.rewrite.originalQuery, "보증 기간은 몇 년인가요?")
    }

    @MainActor
    func testTitleAndQuestionCapsMeasureTheTrimmedForm() async throws {
        let indexURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentdoccore-limit-test-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: indexURL) }
        // Stored originals are stubbed out, as in the title test
        // above: this pins cap admission, not file storage.
        let library = AgentDocLibrary(
            indexURL: indexURL,
            backend: RuleBasedIntelligenceBackend(),
            deleteStoredFile: { _ in },
            writeStoredText: { _, _ in }
        )
        let padding = String(repeating: " \n", count: 5_000)

        // At the cap once trimmed, however much padding surrounds
        // it: the caps measure the trimmed form, and the trimmed
        // form is what is stored and processed.
        let atCapTitle = String(
            repeating: "제", count: AgentDocLibraryLimits.maxTitleCharacters
        )
        let document = try await library.importText(
            title: padding + atCapTitle + padding, text: "본문"
        )
        XCTAssertEqual(document.title, atCapTitle)

        let atCapQuestion = String(
            repeating: "질", count: AgentDocLibraryLimits.maxQuestionCharacters
        )
        let result = try await library.ask(padding + atCapQuestion + padding)
        XCTAssertEqual(result.rewrite.originalQuery, atCapQuestion)

        // One character past the cap is too long even padded, and
        // padding alone is empty, on both paths.
        await XCTAssertThrowsErrorAsync(
            try await library.importText(
                title: padding + atCapTitle + "제" + padding, text: "본문"
            )
        ) {
            XCTAssertEqual(
                $0 as? AgentDocLibraryError,
                .titleTooLong(limit: AgentDocLibraryLimits.maxTitleCharacters)
            )
        }
        await XCTAssertThrowsErrorAsync(
            try await library.ask(padding + atCapQuestion + "질" + padding)
        ) {
            XCTAssertEqual(
                $0 as? AgentDocLibraryError,
                .questionTooLong(limit: AgentDocLibraryLimits.maxQuestionCharacters)
            )
        }
        await XCTAssertThrowsErrorAsync(
            try await library.importText(title: padding, text: "본문")
        ) { XCTAssertEqual($0 as? AgentDocLibraryError, .emptyTitle) }
        await XCTAssertThrowsErrorAsync(try await library.ask(padding)) {
            XCTAssertEqual($0 as? AgentDocLibraryError, .emptyQuestion)
        }
    }

    @MainActor
    func testImportTextSizeLimitPrecedesEmptiness() async {
        let (library, indexURL) = makeLibrary()
        defer { try? FileManager.default.removeItem(at: indexURL) }

        // Oversized whitespace-only text is rejected by size, not
        // copied by a trim-based emptiness check first.
        let oversizedBlank = String(
            repeating: " ",
            count: AgentDocLibraryLimits.maxTextBytes + 1
        )
        await XCTAssertThrowsErrorAsync(
            try await library.importText(title: "메모", text: oversizedBlank)
        ) {
            XCTAssertEqual(
                $0 as? AgentDocLibraryError,
                .textTooLarge(limitBytes: AgentDocLibraryLimits.maxTextBytes)
            )
        }
    }

    @MainActor
    func testImportTextContentFailuresSurfaceAsPublicErrors() async {
        let (library, indexURL) = makeLibrary()
        defer { try? FileManager.default.removeItem(at: indexURL) }

        // Content problems past the size/emptiness checks are still
        // invalid input: the host app must see AgentDocLibraryError,
        // not the internal ImportFailure it cannot switch on.
        await XCTAssertThrowsErrorAsync(
            try await library.importText(title: "메모", text: "보증 기간\u{0}2년")
        ) { XCTAssertEqual($0 as? AgentDocLibraryError, .invalidTextContent) }

        let overlongLine = String(
            repeating: "가",
            count: PlainTextImportAdapter.maxLineCharacters + 1
        )
        await XCTAssertThrowsErrorAsync(
            try await library.importText(title: "메모", text: overlongLine)
        ) { XCTAssertEqual($0 as? AgentDocLibraryError, .textContentLimit) }

        // Zero-width spaces pass the facade's whitespace scan but
        // carry no readable content, so the adapter reports empty;
        // that must read as emptyText, not an internal failure.
        await XCTAssertThrowsErrorAsync(
            try await library.importText(title: "메모", text: "\u{200B}\u{200B}")
        ) { XCTAssertEqual($0 as? AgentDocLibraryError, .emptyText) }

        let documents = await library.documents
        XCTAssertTrue(documents.isEmpty)
    }

    @MainActor
    func testImportPDFRejectsNonPDFContent() async throws {
        let (library, indexURL) = makeLibrary()
        defer { try? FileManager.default.removeItem(at: indexURL) }

        // A .pdf file whose bytes are not a PDF must be rejected as invalid,
        // not crash or register an empty document.
        let fakePDF = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentdoccore-fake-\(UUID().uuidString).pdf")
        try Data("this is not a pdf".utf8).write(to: fakePDF)
        defer { try? FileManager.default.removeItem(at: fakePDF) }

        await XCTAssertThrowsErrorAsync(try await library.importPDF(at: fakePDF)) {
            XCTAssertEqual($0 as? AgentDocLibraryError, .invalidPDF)
        }
        let documents = await library.documents
        XCTAssertTrue(documents.isEmpty)
    }

    @MainActor
    func testImportPDFRejectsOversizedFile() async throws {
        let (library, indexURL) = makeLibrary()
        defer { try? FileManager.default.removeItem(at: indexURL) }

        // Sparse file just past the limit: rejected by size before parsing.
        let bigPDF = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentdoccore-big-\(UUID().uuidString).pdf")
        FileManager.default.createFile(atPath: bigPDF.path, contents: nil)
        let handle = try FileHandle(forWritingTo: bigPDF)
        try handle.truncate(atOffset: UInt64(AgentDocLibraryLimits.maxPDFBytes + 1))
        try handle.close()
        defer { try? FileManager.default.removeItem(at: bigPDF) }

        await XCTAssertThrowsErrorAsync(try await library.importPDF(at: bigPDF)) {
            XCTAssertEqual(
                $0 as? AgentDocLibraryError,
                .pdfTooLarge(limitBytes: AgentDocLibraryLimits.maxPDFBytes)
            )
        }
    }
}

/// Async variant of `XCTAssertThrowsError`.
///
/// Main-actor isolated because callers pass main-actor-isolated
/// expressions (the library facade) and error handlers; a
/// nonisolated helper would send those closures across isolation
/// domains, which Swift 6 rejects as a data-race risk.
@MainActor
func XCTAssertThrowsErrorAsync<T>(
    _ expression: @autoclosure () async throws -> T,
    _ errorHandler: (Error) -> Void = { _ in },
    file: StaticString = #filePath,
    line: UInt = #line
) async {
    do {
        _ = try await expression()
        XCTFail("Expected an error to be thrown", file: file, line: line)
    } catch {
        errorHandler(error)
    }
}

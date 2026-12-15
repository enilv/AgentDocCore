import CoreGraphics
import XCTest
@testable import AgentDocCore

/// A stored original's lifetime follows its document. Removing a
/// document must delete the copied file (not just the library entry
/// and index rows), a failed file deletion must restore the document
/// so removal can be retried, and a PDF import that fails while
/// registering must not leave its copied original behind.
final class StoredFileLifecycleTests: XCTestCase {
    /// Records deletions and can be told to fail them, standing in for
    /// the real imported-documents storage.
    private final class Deleter: @unchecked Sendable {
        private let lock = NSLock()
        private var recordedNames: [String] = []
        private var failing = false

        var names: [String] {
            lock.lock()
            defer { lock.unlock() }
            return recordedNames
        }

        func setFailing(_ value: Bool) {
            lock.lock()
            failing = value
            lock.unlock()
        }

        func delete(_ name: String) throws {
            lock.lock()
            let shouldFail = failing
            if !shouldFail { recordedNames.append(name) }
            lock.unlock()
            if shouldFail {
                throw NSError(domain: "StoredFileLifecycleTests", code: 1)
            }
        }
    }

    @MainActor
    private func makeLibrary(deleter: Deleter) -> (AgentDocLibrary, URL) {
        let indexURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("agentdoccore-stored-file-test-\(UUID().uuidString).sqlite")
        let library = AgentDocLibrary(
            indexURL: indexURL,
            backend: RuleBasedIntelligenceBackend(),
            deleteStoredFile: deleter.delete,
            // Text imports store their original; keep that write out
            // of the real imported-documents storage in these tests.
            writeStoredText: { _, _ in }
        )
        return (library, indexURL)
    }

    @MainActor
    func testRemoveDocumentDeletesStoredFile() async throws {
        let deleter = Deleter()
        let (library, indexURL) = makeLibrary(deleter: deleter)
        defer { try? FileManager.default.removeItem(at: indexURL) }

        let document = try await library.importText(
            title: "보증서", text: "보증 기간은 2년입니다.")
        try await library.removeDocument(id: document.id)

        XCTAssertEqual(deleter.names, [document.storedFilename])
        let documents = await library.documents
        XCTAssertTrue(documents.isEmpty)
    }

    @MainActor
    func testRemoveUnknownDocumentDeletesNothing() async throws {
        let deleter = Deleter()
        let (library, indexURL) = makeLibrary(deleter: deleter)
        defer { try? FileManager.default.removeItem(at: indexURL) }

        try await library.removeDocument(id: UUID())

        XCTAssertTrue(deleter.names.isEmpty)
    }

    @MainActor
    func testFailedStoredFileDeletionRestoresDocumentForRetry() async throws {
        let deleter = Deleter()
        let (library, indexURL) = makeLibrary(deleter: deleter)
        defer { try? FileManager.default.removeItem(at: indexURL) }

        let document = try await library.importText(
            title: "냉장고 보증서",
            text: """
            냉장고 보증 안내
            이 제품의 보증 기간은 구매일로부터 2년입니다.
            보증 기간 안에는 무상 수리를 받을 수 있습니다.
            """)
        deleter.setFailing(true)
        await XCTAssertThrowsErrorAsync(
            try await library.removeDocument(id: document.id))

        // The document is back, chunks included, so the user can retry
        // instead of the stored file being stranded unreferenced.
        var documents = await library.documents
        XCTAssertEqual(documents.map(\.id), [document.id])
        let result = try await library.ask("보증 기간은 몇 년인가요?")
        XCTAssertFalse(result.results.isEmpty)

        deleter.setFailing(false)
        try await library.removeDocument(id: document.id)
        documents = await library.documents
        XCTAssertTrue(documents.isEmpty)
        XCTAssertEqual(deleter.names, [document.storedFilename])
    }

    @MainActor
    func testFailedPDFRegisterRemovesCopiedOriginal() async throws {
        // A directory where the index file should be makes registering
        // fail after the PDF has already been copied into stored
        // documents; the copy must not survive as an orphan.
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "agentdoccore-stored-file-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let sourceURL = directory.appendingPathComponent("manual.pdf")
        var mediaBox = CGRect(x: 0, y: 0, width: 612, height: 792)
        let context = try XCTUnwrap(CGContext(sourceURL as CFURL, mediaBox: &mediaBox, nil))
        context.beginPDFPage(nil)
        context.endPDFPage()
        context.closePDF()

        let storedDirectory = try DocumentImportService.importedDocumentsDirectory()
        func storedNames() -> Set<String> {
            Set((try? FileManager.default.contentsOfDirectory(atPath: storedDirectory.path)) ?? [])
        }
        let before = storedNames()
        // If this regresses, do not leave the orphan behind either.
        defer {
            for name in storedNames().subtracting(before) {
                try? FileManager.default.removeItem(
                    at: storedDirectory.appendingPathComponent(name))
            }
        }

        let library = AgentDocLibrary(indexURL: directory)
        await XCTAssertThrowsErrorAsync(try await library.importPDF(at: sourceURL))

        let documents = await library.documents
        XCTAssertTrue(documents.isEmpty)
        XCTAssertEqual(storedNames(), before)
    }
}

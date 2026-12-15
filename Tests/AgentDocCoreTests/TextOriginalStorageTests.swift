import XCTest
@testable import AgentDocCore

/// A text import's stored filename must name a real stored original,
/// like a copied PDF. Before this, `importText` minted a `.txt`
/// stored filename but wrote nothing, so original-text lookup always
/// failed and the document reported its original as missing.
final class TextOriginalStorageTests: XCTestCase {
    /// In-memory stand-in for the imported-documents storage.
    private final class Storage: @unchecked Sendable {
        private let lock = NSLock()
        private var files: [String: Data] = [:]
        private var writeFails = false

        var names: [String] {
            lock.lock()
            defer { lock.unlock() }
            return files.keys.sorted()
        }

        func data(for name: String) -> Data? {
            lock.lock()
            defer { lock.unlock() }
            return files[name]
        }

        func setWriteFails(_ value: Bool) {
            lock.lock()
            writeFails = value
            lock.unlock()
        }

        func write(_ name: String, _ data: Data) throws {
            lock.lock()
            let shouldFail = writeFails
            if !shouldFail { files[name] = data }
            lock.unlock()
            if shouldFail {
                throw NSError(domain: "TextOriginalStorageTests", code: 1)
            }
        }

        func delete(_ name: String) throws {
            lock.lock()
            files[name] = nil
            lock.unlock()
        }
    }

    @MainActor
    private func makeLibrary(
        storage: Storage, indexURL: URL
    ) -> AgentDocLibrary {
        AgentDocLibrary(
            indexURL: indexURL,
            backend: RuleBasedIntelligenceBackend(),
            deleteStoredFile: storage.delete,
            writeStoredText: storage.write
        )
    }

    private func temporaryIndexURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "agentdoccore-text-original-test-\(UUID().uuidString).sqlite")
    }

    @MainActor
    func testImportTextStoresOriginalAndRemovalDeletesIt() async throws {
        let storage = Storage()
        let indexURL = temporaryIndexURL()
        defer { try? FileManager.default.removeItem(at: indexURL) }
        let library = makeLibrary(storage: storage, indexURL: indexURL)

        let text = "보증 안내\n보증 기간은 구매일로부터 2년입니다."
        let document = try await library.importText(title: "보증서", text: text)

        XCTAssertEqual(storage.names, [document.storedFilename])
        XCTAssertEqual(
            storage.data(for: document.storedFilename), Data(text.utf8))

        try await library.removeDocument(id: document.id)
        XCTAssertTrue(storage.names.isEmpty)
    }

    @MainActor
    func testFailedRegisterRemovesStoredText() async throws {
        // A directory where the index file should be makes registering
        // fail after the original was stored; the stored text must
        // not survive as an orphan.
        let storage = Storage()
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "agentdoccore-text-original-test-\(UUID().uuidString)",
                isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let library = makeLibrary(storage: storage, indexURL: directory)

        await XCTAssertThrowsErrorAsync(
            try await library.importText(
                title: "보증서", text: "보증 기간은 2년입니다."))

        XCTAssertTrue(storage.names.isEmpty)
        let documents = await library.documents
        XCTAssertTrue(documents.isEmpty)
    }

    @MainActor
    func testFailedStoredWriteRegistersNothing() async throws {
        let storage = Storage()
        storage.setWriteFails(true)
        let indexURL = temporaryIndexURL()
        defer { try? FileManager.default.removeItem(at: indexURL) }
        let library = makeLibrary(storage: storage, indexURL: indexURL)

        await XCTAssertThrowsErrorAsync(
            try await library.importText(
                title: "보증서", text: "보증 기간은 2년입니다."))

        XCTAssertTrue(storage.names.isEmpty)
        let documents = await library.documents
        XCTAssertTrue(documents.isEmpty)
    }
}

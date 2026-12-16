import AgentDocCore
import SwiftUI
import UniformTypeIdentifiers

/// Import a PDF or text file, ask a question, and see the grounded answer
/// with its cited evidence. Everything stays on device.
struct ContentView: View {
    @State private var library = AgentDocLibrary()
    @State private var documents: [UserDocument] = []
    @State private var question = DemoWarrantySample.question
    @State private var answer: GroundedAnswer?
    @State private var status = "문서를 가져오거나 샘플을 불러오세요."
    @State private var importing = false
    @State private var busy = false
    @State private var pendingRemoval: UserDocument?

    var body: some View {
        NavigationStack {
            Form {
                Section("문서") {
                    if documents.isEmpty {
                        Text("아직 문서가 없습니다.").foregroundStyle(.secondary)
                    }
                    ForEach(documents) { document in
                        HStack {
                            VStack(alignment: .leading) {
                                Text(document.title)
                                Text(document.detailSummary)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("삭제", role: .destructive) { pendingRemoval = document }
                                .buttonStyle(.borderless)
                        }
                    }
                    Button("PDF 또는 TXT 가져오기") { importing = true }
                    Button("샘플 보증서 불러오기") {
                        perform { await importSample() }
                    }
                }
                Section("질문") {
                    TextField("질문", text: $question)
                    Button("근거와 함께 답하기") {
                        perform { await ask() }
                    }
                    .disabled(documents.isEmpty || question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                if let answer {
                    Section("답변") {
                        DemoAnswerCard(answer: answer)
                    }
                }
                Section {
                    Text(status).font(.caption).foregroundStyle(.secondary)
                }
            }
            .disabled(busy)
            .onChange(of: question) {
                answer = nil
                status = "질문을 입력한 후 답하기를 눌러주세요."
            }
            .confirmationDialog("문서를 삭제할까요?", isPresented: Binding(
                get: { pendingRemoval != nil },
                set: { if !$0 { pendingRemoval = nil } }
            ), presenting: pendingRemoval) { document in
                Button("삭제", role: .destructive) {
                    perform { await remove(document) }
                }
            } message: { document in
                Text("‘\(document.title)’의 앱 내 사본과 색인을 삭제합니다. 선택했던 원본 파일은 유지됩니다.")
            }
            .navigationTitle("AgentDocCore 예제")
            .fileImporter(
                isPresented: $importing,
                allowedContentTypes: [.pdf, .plainText]
            ) { result in
                perform { await importFile(result) }
            }
        }
    }

    private func perform(_ operation: @escaping @MainActor () async -> Void) {
        guard !busy else { return }
        busy = true
        answer = nil
        status = "처리 중입니다."
        Task {
            defer { busy = false }
            await operation()
        }
    }

    private func remove(_ document: UserDocument) async {
        do {
            try await library.removeDocument(id: document.id)
            status = "문서를 삭제했습니다."
        } catch {
            status = "삭제 실패: \(error.localizedDescription)"
        }
        await refresh()
    }

    private func importSample() async {
        do {
            try await library.importText(
                title: DemoWarrantySample.title, text: DemoWarrantySample.text
            )
            await refresh()
            status = "샘플을 불러왔습니다. 질문해 보세요."
        } catch {
            status = "가져오기 실패: \(error.localizedDescription)"
        }
    }

    private func importFile(_ result: Result<URL, Error>) async {
        do {
            let url = try result.get()
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            if url.pathExtension.lowercased() == "pdf" {
                try await library.importPDF(at: url)
            } else {
                let file = try FileHandle(forReadingFrom: url)
                defer { try? file.close() }
                let limit = AgentDocLibraryLimits.maxTextBytes
                var data = Data()
                while data.count <= limit,
                      let part = try file.read(upToCount: min(65_536, limit + 1 - data.count)),
                      !part.isEmpty {
                    data.append(part)
                }
                guard data.count <= limit else {
                    throw AgentDocLibraryError.textTooLarge(limitBytes: limit)
                }
                guard let text = String(data: data, encoding: .utf8) else {
                    status = "UTF-8 형식으로 저장한 텍스트 파일을 선택해 주세요."
                    return
                }
                try await library.importText(
                    title: url.deletingPathExtension().lastPathComponent,
                    text: text
                )
            }
            await refresh()
            status = "가져왔습니다: \(url.lastPathComponent)"
        } catch {
            status = "가져오기 실패: \(error.localizedDescription)"
        }
    }

    private func ask() async {
        do {
            let result = try await library.ask(question)
            answer = result.answer
            status = result.answer.title
        } catch {
            status = "질문 실패: \(error.localizedDescription)"
        }
    }

    private func refresh() async {
        documents = await library.documents
    }
}

enum DemoWarrantySample {
    static let title = "냉장고 보증서"
    static let question = "보증 기간은 몇 년인가요?"
    static let text = """
    냉장고 보증 안내
    이 제품의 보증 기간은 구매일로부터 2년입니다.
    보증 기간 안에는 무상 수리를 받을 수 있습니다.
    """
}

struct DemoAnswerCard: View {
    let answer: GroundedAnswer

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(answer.summary).font(.headline)
            ForEach(answer.snippets.filter { $0.sourceChunkID != nil }) { snippet in
                VStack(alignment: .leading, spacing: 4) {
                    Label(snippet.citation, systemImage: "doc.text")
                        .font(.caption.bold())
                        .foregroundStyle(.secondary)
                    Text(snippet.body).font(.callout)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

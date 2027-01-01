import AgentDocCore
import SwiftUI
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Import a PDF or text file, ask a question, and see the grounded answer
/// with its cited evidence. Everything stays on device.
struct ContentView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var library = AgentDocLibrary()
    @State private var documents: [UserDocument] = []
    @State private var question = ""
    @State private var sampleID: UUID?
    @FocusState private var editing: Bool
    @State private var answer: DemoResponse?
    @State private var status = ""
    @State private var useAppleModel = false
    @State private var appleModelAvailable: Bool?
    @State private var importing = false
    @State private var busy = false
    @State private var pendingRemoval: UserDocument?
    @State private var inspecting: UserDocument?

    private var canAsk: Bool {
        !busy && documents.contains { $0.hasSearchableText }
            && DemoInput.hasContent(question)
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { scroll in
                Form {
                    documentSection
                    if documents.contains(where: { $0.hasSearchableText }) {
                        questionSection
                    }
                    if busy {
                        ProgressView(status)
                    } else if !status.isEmpty {
                        Text(status).font(.callout).foregroundStyle(.secondary)
                    }
                    if let answer {
                        Section {
                            DemoAnswerCard(response: answer, library: library)
                                .textSelection(.enabled)
                                .id("result")
                        } header: {
                            Label(answer.heading, systemImage: answer.fact == nil ? "questionmark.circle" : "checkmark.seal")
                        }
                    }
                }
                .formStyle(.grouped)
                .scrollDismissesKeyboard(.interactively)
                .disabled(busy)
                .onChange(of: answer != nil) {
                    if answer != nil {
                        withAnimation(reduceMotion ? nil : .default) { scroll.scrollTo("result", anchor: .top) }
                    }
                }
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
            .sheet(item: $inspecting) { PDFCountInspector(library: library, document: $0).id($0.id) }
            .navigationTitle("문서에 질문하기")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .fileImporter(
                isPresented: $importing,
                allowedContentTypes: [.pdf, .plainText]
            ) { result in
                perform { await importFile(result) }
            }
        }
    }

    private var documentSection: some View {
        Section {
            if documents.isEmpty {
                Label("파일 없이 샘플로 시작할 수 있어요.", systemImage: "doc.text.magnifyingglass")
                    .foregroundStyle(.secondary)
            }
            ForEach(documents) { document in
                let layout = typeSize.isAccessibilitySize
                    ? AnyLayout(VStackLayout(alignment: .leading))
                    : AnyLayout(HStackLayout())
                layout {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(document.title).font(.headline)
                        Text(document.detailSummary)
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                    if !typeSize.isAccessibilitySize { Spacer() }
                    Button("삭제", role: .destructive) { pendingRemoval = document }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("\(document.title) 삭제")
                }
                if !document.isPlainText && document.hasSearchableText {
                    Button { inspecting = document } label: {
                        Label("PDF 표의 셀 확인", systemImage: "tablecells")
                    }
                    .accessibilityLabel("\(document.title) PDF 표의 셀 확인")
                }
            }
            if sampleID == nil {
                Button { perform { await importSample() } } label: {
                    Label("샘플 보증서 불러오기", systemImage: "doc.badge.plus")
                }
            }
            Button { importing = true } label: {
                Label("PDF 또는 TXT 가져오기", systemImage: "folder")
            }
        } header: {
            Text("문서")
        } footer: {
            Text("문서 목록은 앱을 닫으면 사라지지만 사본과 색인은 남습니다. 종료 전에 각 문서를 삭제하세요.")
        }
    }

    private var questionSection: some View {
        Section("질문") {
            TextField("문서에서 궁금한 점을 입력하세요", text: Binding(
                get: { question },
                set: { question = $0; answer = nil; status = "" }
            ))
            .labelsHidden()
            .focused($editing)
            .submitLabel(.search)
            .onSubmit { submit() }
            if sampleID != nil {
                Menu("샘플 질문 선택") {
                    ForEach(DemoWarrantySample.prompts, id: \.self) { prompt in
                        Button(prompt) {
                            question = prompt
                            answer = nil
                            status = ""
                        }
                    }
                }
            }
            Toggle("Apple 온디바이스 모델로 답변 다듬기", isOn: $useAppleModel)
                .onChange(of: useAppleModel) {
                    answer = nil
                }
            if useAppleModel {
                Text(appleModelAvailable == false
                     ? "이 기기에서 아직 모델을 사용할 수 없습니다. 로컬 규칙으로 답합니다."
                     : "근거를 고른 뒤, 허용된 짧은 문장만 이 기기에서 다듬습니다.")
                    .font(.caption).foregroundStyle(.secondary)
                    .task { appleModelAvailable = await FoundationModelsIntelligenceBackend().isAvailable }
            }
            Button(action: submit) {
                Label("근거와 함께 답하기", systemImage: "magnifyingglass")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(!canAsk)
        }
    }

    private func submit() {
        guard canAsk else { return }
        editing = false
        perform { await ask() }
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
            guard sampleID == nil else { return }
            let sample = try await library.importText(
                title: DemoWarrantySample.title, text: DemoWarrantySample.text
            )
            await refresh()
            sampleID = sample.id
            if question.isEmpty { question = DemoWarrantySample.question }
            status = ""
        } catch {
            await refresh()
            status = "가져오기 실패: \(error.localizedDescription)"
        }
    }

    private func importFile(_ result: Result<URL, Error>) async {
        do {
            let url = try result.get()
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let imported: UserDocument
            if url.pathExtension.lowercased() == "pdf" {
                imported = try await library.importPDF(at: url)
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
                imported = try await library.importText(
                    title: url.deletingPathExtension().lastPathComponent,
                    text: text
                )
            }
            await refresh()
            status = imported.hasSearchableText ? "가져왔습니다: \(imported.title)" : imported.detailSummary
        } catch {
            await refresh()
            status = "가져오기 실패: \(error.localizedDescription)"
        }
    }

    private func ask() async {
        do {
            let result = if useAppleModel {
                try await library.ask(question, using: FoundationModelsIntelligenceBackend())
            } else {
                try await library.askVerified(question)
            }
            answer = DemoResponse(result)
            status = ""
        } catch {
            status = "질문 실패: \(error.localizedDescription)"
        }
    }

    private func refresh() async {
        documents = await library.documents
        if !documents.contains(where: { $0.hasSearchableText }) { question = "" }
        if let id = sampleID, !documents.contains(where: { $0.id == id && $0.hasSearchableText }) {
            sampleID = nil
            if DemoWarrantySample.prompts.contains(question) { question = "" }
        }
    }
}

enum DemoInput {
    static func hasContent(_ text: String) -> Bool {
        text.unicodeScalars.contains {
            let p = $0.properties
            return !p.isWhitespace && !p.isDefaultIgnorableCodePoint
                && p.generalCategory != .control && p.generalCategory != .format
        }
    }
}

enum DemoWarrantySample {
    static let prompts = [question, missingQuestion]
    static let title = "냉장고 보증서"
    static let question = "보증 기간은 몇 년인가요?"
    static let missingQuestion = "냉장고 출장비는 얼마예요?"
    static let text = """
    냉장고 보증 안내입니다.
    이 제품의 보증 기간은 구매일로부터 2년입니다.
    보증 기간 안에는 무상 수리를 받을 수 있습니다.
    """
}

/// Keep the compatibility backend's related-only summary out of the answer UI.
struct DemoResponse {
    let fact: GroundedAnswer?
    let candidates: [RelatedDocumentCandidate]
    let guidance: String

    init(_ result: DocumentQuestionResult) {
        fact = result.answer.evidenceDisposition == .factualAnswer ? result.answer : nil
        candidates = result.relatedCandidates
        // Never reuse a compatibility excerpt as recovery instructions.
        if candidates.isEmpty {
            guidance = result.answer.state == .insufficientEvidence
                ? result.answer.summary : "답을 확인할 문단을 찾지 못했어요. 문서나 검색어를 확인해 주세요."
        } else {
            // Only fixed SDK diagnostics may precede the opt-in passage disclosure.
            // Unknown wording falls back without displaying generated or extracted text.
            let reason: String
            switch result.answer.state == .insufficientEvidence ? result.answer.summary : "" {
            case "원본을 확인할 수 없는 문서를 검색 결과에서 제외했습니다.",
                 "기간과 단위가 일치하는 원문을 확인하지 못했습니다.",
                 "기간과 항목이 일치하는 집계표를 확인하지 못했습니다.",
                 "연도와 단위가 일치하는 표를 확인하지 못했습니다.",
                 "표의 행과 열, 단위 또는 예외 조건을 확인하지 못했습니다.",
                 "같은 시점의 수치가 겹치거나 예외 조건을 확인해야 합니다.":
                reason = result.answer.summary
            default:
                reason = "관련 문단은 있지만 질문의 답을 확인할 수 없어요."
            }
            guidance = reason + " 아래에서 원문을 대조하거나 문서 이름과 조건을 넣어 다시 물어보세요."
        }
    }

    // Local labels distinguish sources in this result without asserting a revision order.
    func sourceName(for candidate: RelatedDocumentCandidate) -> String {
        let chunk = candidate.result.chunk
        let ids = Set(candidates.map(\.result.chunk).filter { $0.documentTitle == chunk.documentTitle }
            .map(\.documentID)).sorted { $0.uuidString < $1.uuidString }
        guard ids.count > 1, let index = ids.firstIndex(of: chunk.documentID) else { return chunk.documentTitle }
        return "\(chunk.documentTitle) · 동명 문서 \(index + 1)/\(ids.count)"
    }

    var heading: String {
        if fact != nil { return "근거 확인" }
        return candidates.isEmpty ? "관련 문단 없음" : "근거 부족"
    }
}

struct DemoAnswerCard: View {
    let response: DemoResponse
    let library: AgentDocLibrary

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let answer = response.fact {
                Text(answer.summary).font(.headline)
                if answer.summaryPath != .localRules {
                    Text(summaryPathLabel(answer)).font(.caption).foregroundStyle(.secondary)
                }
                ForEach(answer.factualCitations) { snippet in
                    VStack(alignment: .leading, spacing: 4) {
                        Label(snippet.citation, systemImage: "doc.text")
                            .font(.caption.bold())
                            .foregroundStyle(.secondary)
                        Text(snippet.body).font(.callout)
                    }
                }
            } else if response.candidates.isEmpty {
                Text(response.guidance)
            } else {
                Text(response.guidance)
                DisclosureGroup("관련 원문 보기 · 답변 근거 아님") {
                    ForEach(response.candidates) { candidate in
                        RelatedPassageView(candidate: candidate, sourceName: response.sourceName(for: candidate), library: library)
                            .id(candidate.id)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func summaryPathLabel(_ answer: GroundedAnswer) -> String {
        switch answer.summaryPath {
        case .localRules: "로컬 규칙"
        case .appleOnDevice: "Apple 온디바이스 모델 응답 검증 완료"
        case .modelUnavailable: "로컬 규칙 결과 · Apple 모델을 사용할 수 없음"
        case .evidenceNotEligible: "로컬 규칙 결과 · 이 답변은 모델에 전달하지 않음"
        case .modelOutputNotUsed: "로컬 규칙 결과 · 모델 응답을 사용하지 않음"
        }
    }
}

/// User-supplied exact mapping for the deliberately opt-in advanced mode.
struct PDFInspectorSchema: Equatable {
    struct Column: Equatable {
        let header: String
        let unit: String
        let decimal: Bool
    }
    let rowHeader: String
    let columns: [Column]
    let copiedLegend: String
    private static let pattern = try! NSRegularExpression(
        pattern: #"^\s*\(\s*(?:units?|단위)\s*:\s*([^()]{1,260})\s*\)\s*$"#, options: .caseInsensitive)

    init?(rowHeader: String, columnLines: String, copiedLegend: String) {
        let label = Self.clean(rowHeader)
        let legend = Self.clean(copiedLegend)
        guard !label.isEmpty, label.count <= 64, !label.contains(where: \.isNewline),
              columnLines.utf8.count <= 2_100, legend.utf8.count <= 900,
              let match = Self.pattern.firstMatch(in: legend, range: NSRange(legend.startIndex..., in: legend)),
              let fields = Range(match.range(at: 1), in: legend) else { return nil }
        let lines = columnLines.split(whereSeparator: \.isNewline)
            .map { Self.clean(String($0)) }.filter { !$0.isEmpty }
        guard (2...7).contains(lines.count) else { return nil }
        let mapped = lines.compactMap { line -> Column? in
            let parts = line.split(separator: "|", omittingEmptySubsequences: false).map { Self.clean(String($0)) }
            guard parts.count == 3, !parts[0].isEmpty, parts[0].count <= 64,
                  !parts[1].isEmpty, parts[1].count <= 36 else { return nil }
            switch parts[2].lowercased() {
            case "정수", "integer": return Column(header: parts[0], unit: parts[1], decimal: false)
            case "소수", "decimal": return Column(header: parts[0], unit: parts[1], decimal: true)
            default: return nil
            }
        }
        let units = legend[fields].split(separator: ",", omittingEmptySubsequences: false).map { Self.normalize(String($0)) }
        guard mapped.count == lines.count, units == mapped.map({ Self.normalize($0.unit) }),
              Set(units).count == units.count,
              Set(([label] + mapped.map(\.header)).map(Self.normalize)).count == mapped.count + 1 else { return nil }
        self.rowHeader = label
        self.columns = mapped
        self.copiedLegend = legend
    }

    func request(region: CGRect, row: String, column: String) -> PDFTableCellRequest? {
        guard let target = columns.first(where: { Self.normalize($0.header) == Self.normalize(column) }) else { return nil }
        return PDFTableCellRequest(rightAlignedIn: region, rowHeader: rowHeader, columns: columns.map {
            .init(header: $0.header, unit: $0.unit, format: $0.decimal ? .decimal : .integer)
        }, rowLabel: row, columnLabel: target.header, unit: target.unit, copiedUnitLegend: copiedLegend)
    }

    static func clean(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    static func normalize(_ text: String) -> String {
        text.precomposedStringWithCanonicalMapping.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}

/// State shared by both selection input paths and by delayed verifications.
struct PDFInspectionReview<Value> {
    struct Source: Equatable, Hashable {
        let document: UUID
        let page: Int
    }

    struct Input: Equatable {
        let source: Source
        let crop: CGRect
        let bandWidth: Double
        let headers: String
        let row: String
        let column: String
        var advanced: PDFInspectorSchema? = nil

        func request(using preview: PDFPageInspectionPreview) -> PDFTableCellRequest? {
            let region = preview.originalBounds(for: crop)
            if let advanced { return advanced.request(region: region, row: row, column: column) }
            let band = CGRect(x: region.minX, y: region.minY, width: region.width * bandWidth, height: region.height)
            return PDFTableCellRequest(unitlessCountIn: region, rowLabelBand: band,
                headers: headers.split(separator: ",").map(String.init), rowLabel: row, columnLabel: column)
        }
    }

    struct Ticket: Equatable {
        let id = UUID()
        let input: Input
    }

    private(set) var crop: CGRect?
    private(set) var result: Value?
    private(set) var notice = ""
    private(set) var pending: Ticket?
    private(set) var rejectedSelection = false

    mutating func invalidate(clearCrop: Bool = false, notice: String = "") {
        if clearCrop { crop = nil }
        pending = nil
        result = nil
        self.notice = notice
        rejectedSelection = false
    }

    mutating func selectPercentages(x: String, y: String, width: String, height: String) {
        let separator = Locale.current.decimalSeparator ?? "."
        let values = [x, y, width, height].compactMap { raw -> Double? in
            let number = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: separator, with: ".")
            guard number.range(of: #"^[+-]?(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)$"#, options: .regularExpression) != nil
            else { return nil }
            return Double(number)
        }
        guard values.count == 4 else { select(.zero); return }
        select(CGRect(x: values[0]/100, y: values[1]/100, width: values[2]/100, height: values[3]/100))
    }

    mutating func select(_ candidate: CGRect) {
        invalidate(clearCrop: true)
        guard [candidate.origin.x, candidate.origin.y, candidate.size.width, candidate.size.height].allSatisfy(\.isFinite),
              candidate.origin.x >= 0, candidate.origin.y >= 0,
              candidate.size.width >= 0.02, candidate.size.height >= 0.02,
              candidate.maxX <= 1, candidate.maxY <= 1 else {
            notice = "표 영역을 다시 지정해 주세요. 영역은 페이지 안에서 가로와 세로가 2% 이상이어야 합니다."
            rejectedSelection = true
            return
        }
        crop = candidate
    }

    mutating func begin(_ input: Input) -> Ticket {
        invalidate(notice: "원본과 대조하는 중입니다.")
        let ticket = Ticket(input: input)
        pending = ticket
        return ticket
    }

    mutating func finish(_ ticket: Ticket, current: Input?, result: Value?, notice: String) {
        guard pending == ticket, current == ticket.input else { return }
        pending = nil
        self.result = result
        self.notice = notice
    }
}

/// A separate explicit check, never an alternate automatic Ask route.
struct PDFCountInspector: View {
    let library: AgentDocLibrary
    let document: UserDocument
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dismiss) private var dismiss
    private let sourceName: String
    init(library: AgentDocLibrary, document: UserDocument, initialPage: Int = 1, sourceName: String? = nil) {
        self.sourceName = sourceName ?? document.title
        self.library = library
        self.document = document
        _page = State(initialValue: initialPage)
    }

    @State private var page: Int
    @State private var pageJump = ""
    @State private var preview: PDFPageInspectionPreview?
    @State private var previewSource: Review.Source?
    @State private var review = Review()
    private typealias Review = PDFInspectionReview<PDFTableCellEvidence>
    private var source: Review.Source { .init(document: document.id, page: page) }
    private var currentPreview: PDFPageInspectionPreview? { previewSource == source ? preview : nil }
    private var input: Review.Input? {
        guard currentPreview != nil, let crop = review.crop, drag == nil else { return nil }
        let rowName = PDFInspectorSchema.clean(row)
        let columnName = PDFInspectorSchema.clean(column)
        guard !rowName.isEmpty, !columnName.isEmpty else { return nil }
        if advancedMode {
            guard let schema = activeSchema,
                  schema.columns.contains(where: { PDFInspectorSchema.normalize($0.header) == PDFInspectorSchema.normalize(columnName) })
            else { return nil }
            return .init(source: source, crop: crop, bandWidth: 0, headers: "", row: rowName, column: columnName,
                         advanced: schema)
        }
        let names = headers.split(separator: ",", omittingEmptySubsequences: false)
            .map { PDFInspectorSchema.clean(String($0)) }
        guard (2...12).contains(names.count), names.allSatisfy({ !$0.isEmpty }) else { return nil }
        return .init(source: source, crop: crop, bandWidth: bandWidth, headers: names.joined(separator: ","),
                     row: rowName, column: columnName)
    }
    private var activeSchema: PDFInspectorSchema? {
        PDFInspectorSchema(rowHeader: rowHeader, columnLines: typedColumns, copiedLegend: copiedLegend)
    }
    @State private var advancedMode = false
    @State private var rowHeader = ""
    @State private var typedColumns = ""
    @State private var copiedLegend = ""
    @State private var drag: CGRect?
    @State private var bandWidth = 0.25
    @State private var headers = ""
    @State private var row = ""
    @State private var column = ""
    @State private var manual = false
    @State private var x = "10"
    @State private var y = "10"
    @State private var w = "80"
    @State private var h = "80"

    var body: some View {
        NavigationStack {
            ScrollViewReader { scroll in
                Form {
                    Section {
                        Toggle("고급: 단위가 있는 오른쪽 정렬 표", isOn: tracked($advancedMode, clearCrop: true))
                    } footer: {
                        if advancedMode {
                            Text("한 줄짜리 열 제목, 왼쪽의 숫자 행 이름, 같은 순서의 단위 주석이 있는 표만 확인합니다.")
                        }
                    }
                    Section {
                        Text(sourceName).font(.headline)
                        Stepper("원본 \(page)쪽", value: Binding(get: { page }, set: { value in goToPage(value) }),
                                in: 1...max(document.pageCount, 1))
                        if document.pageCount > 8 {
                            HStack {
                                TextField("쪽 번호", text: tracked($pageJump))
                                    .accessibilityIdentifier("PDFInspectorPageJump")
                                    .onSubmit { jump() }
                                Button("이동") { jump() }.buttonStyle(.bordered)
                            }
                        }
                        if let preview = currentPreview {
                            canvas(preview)
                                .id("pdf-inspector-original")
                            Toggle("선택 영역을 숫자로 지정", isOn: $manual)
                            if manual {
                                TextField("왼쪽 (%)", text: tracked($x, clearCrop: true))
                                TextField("위쪽 (%)", text: tracked($y, clearCrop: true))
                                TextField("너비 (%)", text: tracked($w, clearCrop: true))
                                TextField("높이 (%)", text: tracked($h, clearCrop: true))
                                Button("선택 영역 적용") {
                                    review.selectPercentages(x: x, y: y, width: w, height: h)
                                    announceSelectionError()
                                }
                            }
                            if review.rejectedSelection {
                                Text(review.notice).font(.callout).foregroundStyle(.secondary)
                                    .accessibilityIdentifier("PDFTableSelectionStatus")
                            }
                            if review.crop != nil && !advancedMode {
                                Slider(value: tracked($bandWidth), in: 0.05...0.70) {
                                    Text("왼쪽 행 이름 칸 너비")
                                }
                                Text("파란 영역은 행 이름만 덮도록 조절하세요.")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        } else if review.notice.isEmpty {
                            ProgressView("원본 쪽 불러오는 중")
                        }
                    } header: { Text("원본에서 표 선택") } footer: {
                        Text(advancedMode
                            ? "표 제목·각주는 빼고, 단위 주석부터 열 제목과 본문 마지막 줄까지 한 번에 선택하세요."
                            : "제목·각주를 빼고, 열 제목과 모든 본문 행을 포함하도록 드래그하세요. 왼쪽 행 이름에 제목이 없고 단위 표기가 없는 개수 표만 확인합니다.")
                    }
                    Section("원본 표기 그대로") {
                        if advancedMode {
                            PDFAdvancedSchemaFields(rowHeader: tracked($rowHeader), columnLines: tracked($typedColumns),
                                                    copiedLegend: tracked($copiedLegend), valid: activeSchema != nil)
                        } else {
                            TextField("열 제목 전체, 왼쪽부터 쉼표로 구분", text: tracked($headers))
                        }
                        TextField("확인할 행 이름", text: tracked($row))
                        TextField("확인할 열 제목", text: tracked($column))
                        Button("이 셀 확인", action: verify)
                            .buttonStyle(.borderedProminent)
                            .disabled(input == nil || review.pending != nil)
                    }
                    if let result = review.result, result.pageNumber == page, result.documentID == document.id {
                        Section("원본에서 확인한 셀") {
                            Text(result.unit.isEmpty ? result.literalCell : "\(result.literalCell) \(result.unit)")
                                .font(.title2).bold()
                                .accessibilityIdentifier("PDFVerifiedCellValue")
                            Text("\(sourceName) · \(result.pageNumber)쪽 · \(result.rowLabel) × \(result.columnLabel)")
                                .foregroundStyle(.secondary)
                            Text(result.unitLegendBounds == nil
                                ? "원본에서 초록색으로 표시했습니다. 이 표 밖의 다른 기록은 비교하지 않았습니다."
                                : "초록색은 확인한 셀, 보라색은 대조한 단위 주석입니다. 다른 표나 기록은 비교하지 않았습니다.")
                                .font(.caption)
                            if let preview = currentPreview {
                                Button("원본 표시 보기") {
                                    let upper = preview.normalizedBounds(for: result.cellBounds).midY < 0.5
                                    withAnimation(reduceMotion ? nil : .default) { scroll.scrollTo("pdf-inspector-original", anchor: upper ? .top : .bottom) }
                                }
                            }
                        }
                    } else if !review.notice.isEmpty && !review.rejectedSelection {
                        Text(review.notice).font(.callout).foregroundStyle(.secondary)
                            .accessibilityIdentifier("PDFTableSelectionStatus")
                    }
                }
                .formStyle(.grouped)
            }
            .task(id: source) { await load(source) }
            .onDisappear { clearPage() }
            .navigationTitle("PDF 표의 셀 확인")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("닫기") { clearPage(); dismiss() } } }
        }
        #if os(macOS)
        .frame(minWidth: 570, minHeight: 680)
        #endif
    }

    @ViewBuilder private func canvas(_ preview: PDFPageInspectionPreview) -> some View {
        GeometryReader { g in
            let size = g.size
            ZStack(alignment: .topLeading) {
                pageImage(preview.pngData).resizable().frame(width: size.width, height: size.height)
                if let selected = drag ?? review.crop {
                    overlay(selected, size: size, color: .orange)
                    if drag == nil && !advancedMode {
                        overlay(CGRect(x: selected.minX, y: selected.minY, width: selected.width * bandWidth,
                                       height: selected.height), size: size, color: .blue)
                    }
                }
                if let result = review.result, drag == nil {
                    overlay(preview.normalizedBounds(for: result.cellBounds), size: size, color: .green)
                    if let legend = result.unitLegendBounds {
                        overlay(preview.normalizedBounds(for: legend), size: size, color: .purple)
                    }
                }
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 6)
                .onChanged {
                    if drag == nil { review.invalidate(clearCrop: true) }
                    drag = selection(from: $0.startLocation, to: $0.location, size: size)
                }
                .onEnded {
                    let selected = selection(from: $0.startLocation, to: $0.location, size: size)
                    drag = nil
                    review.select(selected)
                    announceSelectionError()
                    guard review.crop != nil else { return }
                    let percent = FloatingPointFormatStyle<Double>.number.precision(.fractionLength(0...4))
                    x = percent.format(selected.minX * 100); y = percent.format(selected.minY * 100)
                    w = percent.format(selected.width * 100); h = percent.format(selected.height * 100)
                })
        }
        .aspectRatio(preview.pageBounds.width / preview.pageBounds.height, contentMode: .fit)
        .accessibilityLabel("원본 PDF \(page)쪽")
    }

    private func overlay(_ r: CGRect, size: CGSize, color: Color) -> some View {
        Rectangle().fill(color.opacity(0.20)).overlay { Rectangle().strokeBorder(color, lineWidth: 2) }
            .frame(width: size.width * r.width, height: size.height * r.height)
            .offset(x: size.width * r.minX, y: size.height * r.minY)
            .allowsHitTesting(false).accessibilityHidden(true)
    }

    private func selection(from a: CGPoint, to b: CGPoint, size: CGSize) -> CGRect {
        guard size.width > 0, size.height > 0 else { return .zero }
        func clamp(_ n: CGFloat) -> CGFloat { min(max(n, 0), 1) }
        let ax = clamp(a.x/size.width), bx = clamp(b.x/size.width)
        let ay = clamp(a.y/size.height), by = clamp(b.y/size.height)
        return CGRect(x: min(ax,bx), y: min(ay,by), width: abs(ax-bx), height: abs(ay-by))
    }

    private func pageImage(_ bytes: Data) -> Image {
        #if os(macOS)
        if let image = NSImage(data: bytes) { return Image(nsImage: image) }
        #else
        if let image = UIImage(data: bytes) { return Image(uiImage: image) }
        #endif
        return Image(systemName: "doc")
    }

    private func tracked<T>(_ binding: Binding<T>, clearCrop: Bool = false) -> Binding<T> {
        Binding(get: { binding.wrappedValue }, set: {
            review.invalidate(clearCrop: clearCrop)
            binding.wrappedValue = $0
        })
    }

    private func jump() {
        guard let target = Int(PDFInspectorSchema.clean(pageJump)), (1...max(1, document.pageCount)).contains(target) else {
            review.invalidate(notice: "1~\(document.pageCount) 사이의 원본 쪽 번호를 입력해 주세요.")
            return
        }
        goToPage(target)
    }

    private func goToPage(_ target: Int) {
        pageJump = ""
        guard target != page else { return }
        clearPage()
        page = target
    }

    private func clearPage() {
        preview = nil
        previewSource = nil
        drag = nil
        review.invalidate(clearCrop: true)
    }

    private func announceSelectionError() {
        if review.rejectedSelection {
            AccessibilityNotification.Announcement(review.notice).post()
        }
    }

    private func load(_ requested: Review.Source) async {
        guard !Task.isCancelled, requested == source else { return }
        clearPage()
        do {
            let loaded = try await library.previewPDFPage(documentID: requested.document, pageNumber: requested.page)
            guard !Task.isCancelled, requested == source else { return }
            preview = loaded
            previewSource = requested
            if loaded == nil { review.invalidate(notice: "이 쪽은 표 확인 화면에서 열 수 없습니다.") }
        } catch {
            guard !Task.isCancelled, requested == source else { return }
            review.invalidate(notice: "원본 쪽을 불러오지 못했습니다.")
        }
    }

    private func verify() {
        guard let preview = currentPreview, let input, let request = input.request(using: preview),
              review.pending == nil else { return }
        let ticket = review.begin(input)
        Task { @MainActor in
            do {
                let evidence = try await library.inspectPDFTableCell(documentID: input.source.document,
                                                                    pageNumber: input.source.page, request: request)
                review.finish(ticket, current: self.input, result: evidence,
                    notice: evidence == nil ? (input.advanced == nil
                        ? "셀을 확인하지 못했습니다. 표 영역과 행·열 제목을 확인해 주세요."
                        : "셀을 확인하지 못했습니다. 표 영역, 열 순서·숫자 형식, 단위 주석을 다시 확인해 주세요.") : "")
            } catch {
                review.finish(ticket, current: self.input, result: nil, notice: "원본과 대조하지 못했습니다.")
            }
        }
    }
}


struct PDFAdvancedSchemaFields: View {
    @Binding var rowHeader: String
    @Binding var columnLines: String
    @Binding var copiedLegend: String
    let valid: Bool

    var body: some View {
        TextField("왼쪽 열 제목 (예: 회차)", text: $rowHeader)
            .accessibilityIdentifier("PDFTableRowHeader")
        VStack(alignment: .leading, spacing: 6) {
            Text("오른쪽 열의 제목 · 단위 · 형식").font(.subheadline)
            TextEditor(text: $columnLines)
                .frame(minHeight: 100)
                .font(.body.monospaced())
                .accessibilityLabel("오른쪽 열 입력")
                .accessibilityIdentifier("PDFTypedColumnLines")
            Text("왼쪽부터 한 줄에 한 열씩: 제목 | 단위 | 정수 또는 소수")
                .font(.caption).foregroundStyle(.secondary)
        }
        TextField("단위 주석 전체 (괄호 포함)", text: $copiedLegend)
            .accessibilityIdentifier("PDFCopiedUnitLegend")
        DisclosureGroup("입력 예 보기") {
            Text("왼쪽 열 제목: 회차\n무게 | kg | 정수\n비율 | % | 소수\n단위 주석: (단위: kg, %)")
                .font(.caption.monospaced())
        }
        if !valid && (!columnLines.isEmpty || !copiedLegend.isEmpty) {
            Text("열의 순서와 단위가 단위 주석 순서와 같은지 확인하세요.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

struct RelatedPDFTarget {
    let document: UserDocument
    let page: Int

    init?(_ inspection: RelatedSourceInspection, documents: [UserDocument]) {
        guard case let .pdfPage(number) = inspection.location,
              let original = documents.first(where: { $0.id == inspection.documentID }),
              !original.isPlainText, number > 0, number <= original.pageCount else { return nil }
        document = original
        page = number
    }
}

struct DemoPassagePreview {
    let excerpt: String
    let isPartial: Bool

    init(_ candidate: RelatedDocumentCandidate) {
        excerpt = candidate.navigationPreview.excerpt
        isPartial = !excerpt.utf8.elementsEqual(candidate.result.chunk.body.utf8)
    }
}

/// Only the original passage is confirmed, never the answer to the question.
private struct RelatedPassageView: View {
    let candidate: RelatedDocumentCandidate
    let sourceName: String
    private var location: String { "\(sourceName) · \(candidate.result.chunk.locationLabel)" }
    let library: AgentDocLibrary
    @State private var expanded = false
    @State private var inspection: RelatedSourceInspection?
    @State private var target: RelatedPDFTarget?
    @State private var showingPage = false
    @State private var unavailable = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(location).font(.caption.bold())
            if !expanded {
                if unavailable {
                    Text("원문 대조에 실패했습니다. 다시 펼쳐 확인해 주세요.").font(.callout)
                } else {
                    let preview = DemoPassagePreview(candidate)
                    if preview.isPartial {
                        Text("문단 일부만 표시 중 · 펼치면 전체 문단을 대조합니다.").font(.caption)
                    }
                    Text(preview.excerpt).font(.callout)
                }
            }
            DisclosureGroup("저장된 원문과 대조", isExpanded: $expanded) {
                if let inspection {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("문단 일치 · 답변은 보류 중").font(.caption.bold())
                        Text(inspection.passage).font(.callout)
                        if let target {
                            Text("추출한 문단에서 표의 숫자나 기호가 빠질 수 있어요. 원본과 비교해 주세요.")
                                .font(.caption)
                            Button("PDF 원본 \(target.page)쪽 보기") { showingPage = true }
                                .buttonStyle(.borderless)
                                .accessibilityLabel("\(sourceName) PDF 원본 \(target.page)쪽 보기")
                                .sheet(isPresented: $showingPage) {
                                    PDFCountInspector(library: library, document: target.document,
                                                      initialPage: target.page, sourceName: sourceName)
                                }
                        }
                    }
                } else if unavailable {
                    Text("저장된 문단을 확인할 수 없어요. 문서를 다시 확인한 뒤 검색해 주세요.")
                } else {
                    ProgressView("원문 대조 중")
                }
            }
            .accessibilityLabel("저장된 원문과 대조, " + location)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: expanded) {
            inspection = nil
            target = nil
            showingPage = false
            guard expanded else { return }
            let source = try? await library.inspectRelatedCandidate(candidate)
            let documents = await library.documents
            guard !Task.isCancelled else { return }
            target = source.flatMap { RelatedPDFTarget($0, documents: documents) }
            inspection = source
            unavailable = source == nil
        }
    }
}

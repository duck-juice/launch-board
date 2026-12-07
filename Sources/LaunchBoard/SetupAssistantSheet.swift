import SwiftUI
import Combine
import LaunchBoardCore

/// The sheet that helps choose "내 서비스" (D-0025): the candidates by source with checkboxes on the left, the selected one in detail on the
/// right, and the buttons that save the person's choice. The assistant (Apple Intelligence) fills in a sentence and a suggestion beside each
/// row when it can; without it the sheet is the same list. It never marks a service by itself.
struct SetupAssistantSheet: View {
    @ObservedObject var model: BoardModel
    let scopeName: String
    @StateObject private var assistant: SetupAssistantController
    @Environment(\.dismiss) private var dismiss

    init(model: BoardModel, scopeName: String, assistant: SetupAssistantController? = nil) {
        self.model = model
        self.scopeName = scopeName
        _assistant = StateObject(wrappedValue: assistant ?? SetupAssistantController.board(model))
    }

    static let minimumSize = CGSize(width: 720, height: 520)

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if assistant.loading {
                ProgressView("서비스를 확인하는 중…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if assistant.emptyKind != nil {
                emptyList
            } else {
                HStack(spacing: 0) {
                    list.frame(minWidth: 420, maxWidth: .infinity, maxHeight: .infinity)
                    Divider()
                    SetupAssistantDetail(assistant: assistant).frame(width: 270).frame(maxHeight: .infinity)
                }
            }
            Divider()
            footer
        }
        .frame(minWidth: Self.minimumSize.width, idealWidth: 920, maxWidth: .infinity, minHeight: Self.minimumSize.height, idealHeight: 640, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("새 서비스 찾기")
        .task {
            #if DEBUG
            SetupAssistantDebug.controller = assistant
            #endif
            assistant.start()
        }
        .onDisappear { assistant.cancel() }
        .onReceive(model.objectWillChange.debounce(for: .milliseconds(400), scheduler: RunLoop.main)) { _ in assistant.refresh() }
    }

    // MARK: Header and status

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("새 서비스 찾기").font(.title2.bold())
            Text("\(scopeName)에서 내 서비스로 표시할 만한 서비스입니다. 도우미는 설명하고 제안만 하며, 무엇을 추가할지는 직접 고릅니다. 서비스를 시작·중지하거나 파일을 바꾸지 않습니다.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            status
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 20).padding(.vertical, 14)
    }

    /// The sentence the other Apple Intelligence screens carry (ExplainViews, ChatViews), for the same reason.
    static let disclosure = "Apple Intelligence가 이 Mac 안에서 생성했습니다. 앱이 가진 사실만 사용하며 틀릴 수 있습니다."

    @ViewBuilder private var status: some View {
        if assistant.explains {
            Text(Self.disclosure).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("setup-disclosure")
        }
        if let line = assistant.fallbackLine {
            Label(line, systemImage: "info.circle").font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("setup-fallback")
        } else if assistant.phase == .running {
            HStack(spacing: 8) {
                ProgressView(value: Double(assistant.progress.done), total: Double(max(assistant.progress.total, 1))).frame(width: 140)
                    .accessibilityLabel("후보 확인 진행률").accessibilityValue("\(assistant.progress.done)/\(assistant.progress.total)")
                Text(assistant.progressText).font(.callout).monospacedDigit().foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("setup-progress")
        } else if assistant.phase == .finished {
            HStack(spacing: 8) {
                let missing = assistant.unexplainedCount
                Label(missing == 0 ? "모든 후보의 설명을 만들었습니다." : "설명 없음 \(missing)개 — 모델이 답하지 못했거나 시간이 걸린 묶음이거나, 물어본 뒤 서비스가 바뀐 것입니다.", systemImage: missing == 0 ? "checkmark.circle" : "exclamationmark.circle")
                    .font(.callout).foregroundStyle(.secondary)
                if missing > 0 { Button("설명 다시 요청") { assistant.retryUnexplained() }.controlSize(.small) }
            }
        }
        if assistant.emptyKind == nil, !assistant.observation.problems.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                Label("일부 서버를 확인하지 못해 이 목록이 전부가 아닐 수 있습니다.", systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.secondary)
                ForEach(assistant.observation.problems.prefix(3), id: \.self) { Text($0).font(.caption).foregroundStyle(.secondary).padding(.leading, 20) }
                if assistant.observation.problems.count > 3 { Text("외 \(assistant.observation.problems.count - 3)곳").font(.caption).foregroundStyle(.secondary).padding(.leading, 20) }
            }
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("setup-observation")
        }
        if let failure = assistant.failure {
            Label(failure, systemImage: "xmark.octagon.fill").font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
        } else if let notice = assistant.notice {
            Label(notice, systemImage: "checkmark.circle.fill").font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("setup-notice")
        }
    }

    // MARK: List

    private var list: some View {
        List(selection: $assistant.focused) {
            ForEach(SetupCandidates.sections, id: \.self) { kind in
                let rows = assistant.rows(of: kind)
                if !rows.isEmpty {
                    Section {
                        ForEach(rows) { row in SetupAssistantRow(assistant: assistant, row: row).tag(row.key) }
                    } header: {
                        Text("\(kind.title) · \(rows.count)").accessibilityLabel("\(kind.title) \(rows.count)개")
                    }
                }
            }
            if !assistant.skippedShown.isEmpty {
                Section {
                    ForEach(assistant.skippedShown) { row in SetupAssistantRow(assistant: assistant, row: row, skipped: true).tag(row.key) }
                } header: {
                    Text("건너뛴 서비스 · \(assistant.skippedShown.count)").accessibilityLabel("건너뛴 서비스 \(assistant.skippedShown.count)개")
                }
            }
            if !assistant.disconnected.isEmpty {
                Section {
                    ForEach(assistant.disconnected) { row in SetupAssistantRow(assistant: assistant, row: row, connected: false).tag(row.key) }
                } header: {
                    Text("지금은 연결되지 않음 · \(assistant.disconnected.count)").accessibilityLabel("지금은 연결되지 않은 서비스 \(assistant.disconnected.count)개")
                }
            }
        }
        .listStyle(.inset)
        .accessibilityLabel("후보 서비스 목록")
    }

    /// "Nothing more to find" is said only of a scope that was observed. A server that did not answer says "확인할 수 없습니다" instead: its
    /// list is not empty, it is unknown.
    @ViewBuilder private var emptyList: some View {
        switch assistant.emptyKind {
        case let .cannotObserve(problems)?:
            ContentUnavailableView {
                Label("확인할 수 없습니다", systemImage: "exclamationmark.triangle")
            } description: {
                VStack(spacing: 4) {
                    Text("서비스 목록을 확인하지 못한 서버가 있어 후보가 없다고 말할 수 없습니다. 연결을 확인한 뒤 다시 여세요.")
                    ForEach(problems, id: \.self) { Text($0).font(.callout) }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityIdentifier("setup-cannot-observe")
        case let .nothingLeft(skipped)?:
            ContentUnavailableView {
                Label("더 찾을 서비스가 없습니다", systemImage: "checkmark.circle")
            } description: {
                Text("macOS 기본 서비스는 후보에서 제외합니다. 이미 내 서비스인 것도 보이지 않습니다."
                     + (skipped > 0 ? " ‘다음에 묻지 않기’로 건너뛴 \(skipped)개는 아래 ‘건너뛴 것 다시 보기’로 볼 수 있습니다." : ""))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityIdentifier("setup-nothing-left")
        case nil:
            EmptyView()
        }
    }

    // MARK: Footer

    /// Two rows, so the sheet's minimum width holds every button with its full text: the choosing helpers above, the three buttons that decide below.
    private var footer: some View {
        VStack(spacing: 10) {
            HStack(spacing: 12) {
                Toggle(isOn: $assistant.showsSkipped) { Text("건너뛴 것 다시 보기" + (assistant.selection.skipped.isEmpty ? "" : " (\(assistant.selection.skipped.count))")) }
                    .toggleStyle(.checkbox).disabled(assistant.selection.skipped.isEmpty)
                if !assistant.suggestedMine.isEmpty {
                    Button("제안 모두 선택 (\(assistant.suggestedMine.count))") { assistant.selectSuggested() }
                        .help("도우미가 ‘내 서비스’로 제안한 서비스를 모두 체크합니다. 추가는 아래 버튼을 눌러야 됩니다.")
                }
                if !assistant.checkedSkipped.isEmpty {
                    Button("건너뜀 해제 (\(assistant.checkedSkipped.count))") { assistant.reviveChecked() }
                        .help("체크한 건너뛴 서비스를 다시 후보로 돌립니다. 내 서비스에는 추가하지 않습니다.")
                }
                Spacer()
            }
            HStack(spacing: 10) {
                Button(assistant.dismissTitle) { assistant.dismissUnchecked() }
                    .disabled(assistant.uncheckedOffered.isEmpty)
                    .help("체크하지 않은 후보 \(assistant.uncheckedOffered.count)개 전부를(화면에 보이지 않는 것도) 다음부터 묻지 않습니다. 서비스는 그대로이고, 건너뛴 것 다시 보기로 되살릴 수 있습니다.")
                Spacer()
                Button("닫기") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("선택한 \(assistant.checkedRows.count)개를 내 서비스에 추가") { assistant.addChecked() }
                    .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
                    .disabled(assistant.checkedRows.isEmpty)
            }
        }
        .padding(.horizontal, 20).padding(.vertical, 12)
    }
}

extension SetupAssistantController {
    /// The controller of a board's sheet: its rows, its lists and its single save, with the system model (or a stand-in in a DEBUG check).
    /// `assistantModel` is for checks that must not reach the system model.
    @MainActor static func board(_ board: BoardModel, assistantModel: (any SetupAssistantModel)? = nil) -> SetupAssistantController {
        let model: any SetupAssistantModel
        #if DEBUG
        model = assistantModel ?? SetupAssistantDebug.model() ?? SystemSetupAssistantModel()
        #else
        model = assistantModel ?? SystemSetupAssistantModel()
        #endif
        // A demo board has no definition files; its stand-ins keep the demo from reading this Mac.
        let enrich: @Sendable (SetupCandidate) -> SetupLocalFacts?
        if board.demo { enrich = { SetupDemo.facts(for: $0) } } else { enrich = { SetupLocalFacts.read(definitionPath: $0.definitionPath) } }
        return SetupAssistantController(model: model, rows: { board.setupRows }, collections: { (board.collections.mine, board.collections.dismissed) },
                                        loading: { board.firstLoad }, observation: { board.setupObservation },
                                        commit: { board.applySetupChange($0) }, enrich: enrich)
    }
}

// MARK: Row

private struct SetupAssistantRow: View {
    @ObservedObject var assistant: SetupAssistantController
    let row: SetupCandidate
    var skipped = false
    var connected = true
    /// `.increased` on the row that is selected: the system draws it on the accent colour, where the badge's own tint would vanish.
    @Environment(\.backgroundProminence) private var prominence

    /// The name by which a person (or VoiceOver) tells the row from another of the same name: with its domain, and the server when it is another.
    private var spokenName: String { assistant.spokenName(for: row) }
    private var serverTitle: String { assistant.serverTitle(of: row) }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            if connected {
                Toggle(isOn: Binding(get: { assistant.isChecked(row.key) }, set: { assistant.setChecked(row.key, $0) })) { EmptyView() }
                    .toggleStyle(.checkbox).labelsHidden()
                    .accessibilityLabel("\(spokenName) 선택")
                    .accessibilityIdentifier("setup-check-\(row.key)")
            } else {
                Image(systemName: "clock.badge.exclamationmark").foregroundStyle(.orange).frame(width: 16).accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(row.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                    if skipped { tag("건너뜀") }
                    Spacer(minLength: 8)
                    if connected { suggestion }
                }
                HStack(spacing: 10) {
                    OriginBadge(provenance: ServiceProvenance(kind: row.kind, evidence: row.evidence, appName: row.appName, homebrew: row.homebrew))
                    if connected { StateBadge(state: row.state) }
                    Text(row.domain).lineLimit(1)
                    if !row.isLocalServer || serverTitle != row.serverName { Text(serverTitle).lineLimit(1) }
                }
                .font(.caption).foregroundStyle(.secondary)
                explanation
            }
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
        .opacity(connected ? 1 : 0.65)
    }

    private func tag(_ text: String) -> some View {
        Text(text).font(.caption2).foregroundStyle(.secondary).padding(.horizontal, 5).padding(.vertical, 1).overlay(Capsule().strokeBorder(.secondary.opacity(0.5)))
    }

    /// The place for the sentence. Without the model there is no place for it at all.
    @ViewBuilder private var explanation: some View {
        if !connected {
            Text("지금은 연결되지 않음 · \(serverTitle)의 지난 관측입니다").font(.callout).foregroundStyle(.secondary)
        } else if let note = assistant.notes[row.key] {
            Text(note.explanation).font(.callout).foregroundStyle(.secondary).lineLimit(2).fixedSize(horizontal: false, vertical: true)
        } else if assistant.changed.contains(row.key) {
            Text("설명 없음(변경됨)").font(.callout).foregroundStyle(.tertiary)
        } else if assistant.unexplained.contains(row.key) {
            Text("설명 없음").font(.callout).foregroundStyle(.tertiary)
        } else if assistant.explains {
            Text(assistant.phase == .running ? "확인 중…" : "확인 대기").font(.callout).foregroundStyle(.tertiary)
        }
    }

    @ViewBuilder private var suggestion: some View {
        if let note = assistant.notes[row.key] {
            switch note.suggestion {
            case .mine:
                Text("제안: 내 서비스")
                    .font(.caption.weight(.medium)).foregroundStyle(prominence == .increased ? AnyShapeStyle(Color.white) : AnyShapeStyle(.tint))
                    .padding(.horizontal, 7).padding(.vertical, 2)
                    .background(Capsule().fill(prominence == .increased ? Color.white.opacity(0.25) : Color.accentColor.opacity(0.14)))
                    .overlay(Capsule().strokeBorder(prominence == .increased ? Color.white.opacity(0.9) : Color.accentColor.opacity(0.5)))
                    .fixedSize()
                    .accessibilityLabel("제안: 내 서비스")
                    .accessibilityIdentifier("setup-badge-\(row.key)")
                    .help(note.reason.isEmpty ? "도우미의 제안입니다. 추가는 직접 고릅니다." : "도우미의 제안: \(note.reason)")
            case .appHelper:
                Text("앱의 도우미로 보임").font(.caption).foregroundStyle(.secondary).fixedSize()
                    .accessibilityLabel("제안: 앱의 도우미로 보임")
                    .help(note.reason)
            case .unsure:
                Text("판단 어려움").font(.caption).foregroundStyle(.secondary).fixedSize()
                    .accessibilityLabel("제안: 판단 어려움")
                    .help(note.reason)
            }
        }
    }
}

// MARK: Detail

private struct SetupAssistantDetail: View {
    @ObservedObject var assistant: SetupAssistantController

    var body: some View {
        ScrollView {
            if let key = assistant.focused, let row = assistant.row(key) {
                VStack(alignment: .leading, spacing: 12) {
                    Text(row.name).font(.headline).textSelection(.enabled)
                    if row.name != row.label { item("Label", row.label) }
                    item("서버", row.isLocalServer ? assistant.serverTitle(of: row) : "\(assistant.serverTitle(of: row)) (원격 · 정의 파일은 볼 수 없음)")
                    item("도메인", row.domain)
                    item("출처", sourceText(row))
                    if !row.evidence.isEmpty { item("출처 근거", row.evidence) }
                    if let note = assistant.notes[key] {
                        item("도우미 설명", note.explanation)
                        item("도우미 제안", note.suggestion.title + (note.reason.isEmpty ? "" : " — \(note.reason)"))
                    }
                    let facts = assistant.facts(for: row)
                    item("프로그램", programText(facts, local: row.isLocalServer))
                    item("정의 파일 위치", facts?.definitionFolder ?? (row.isLocalServer ? "정의 파일을 찾지 못함" : "원격 서버라 알 수 없음"))
                    item("수신 포트", row.portDetail)
                    item("마지막 상태", row.state.rawValue + (row.termination.map { " · " + $0.summary } ?? "") + (row.current ? "" : " (지난 관측)"))
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .contain)
                .accessibilityLabel("선택한 서비스의 상세")
            } else {
                Text("목록에서 서비스를 고르면 자세한 내용이 여기에 보입니다.").foregroundStyle(.secondary).padding(16).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .background(Color(nsColor: .controlBackgroundColor))
    }

    private func item(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.callout).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }

    private func sourceText(_ row: SetupCandidate) -> String {
        var text = row.kind.title
        if row.kind == .appInstalled, let app = row.appName { text += " · \(app)" }
        if row.homebrew { text += " · Homebrew" }
        return text
    }

    private func programText(_ facts: SetupLocalFacts?, local: Bool) -> String {
        guard local else { return "원격 서버라 알 수 없음" }
        guard let location = facts?.programLocation else { return "알 수 없음" }
        return location + (facts?.interpreter.map { " (\($0)로 실행)" } ?? "")
    }

}

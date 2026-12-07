import SwiftUI
import AppKit
import LaunchBoardCore

extension BoardRow {
    /// Facts for the explanation from what the row holds. A remote row has only its snapshot.
    var explainFacts: ExplainFacts {
        ExplainFacts(service: service, provenance: provenance, metrics: metrics, isRemote: !server.isLocal, current: current)
    }
    /// The definition file to read for the explanation: this Mac's own services only.
    var explainDefinitionPath: String? { server.isLocal ? service.path : nil }
    var attentionCandidate: AttentionCandidate {
        AttentionCandidate(id: id, label: service.label, displayName: name, state: service.state, termination: service.runtime?.termination,
                           sourceKind: provenance.kind, evidence: provenance.evidence, current: current)
    }
    /// Whether this row is counted under "주의 필요" (failed, restart trace, invalid signature or unclassified, on a fresh feed). The sidebar
    /// filter and count, the menu bar, the app menu, the summary and the chat all decide it through `AttentionSelector`.
    var needsAttention: Bool { AttentionSelector.counts(attentionCandidate) }
}

/// "이 서비스 설명" in the Services menu and the table's context menu: shows the service in the inspector's overview and asks for
/// its explanation there, so the answer, the progress and the cancel button are the ones the inspector already has.
@MainActor
enum ExplainMenuAction {
    static func isEnabled(_ row: BoardRow?, ui: BoardUIState?, explain: ExplainController) -> Bool {
        guard let row, ui != nil else { return false }
        return explain.canExplain(rowID: row.id)
    }

    /// Does nothing while the item would be disabled, so a stale menu cannot move the selection without asking anything.
    static func perform(_ row: BoardRow, model: BoardModel, ui: BoardUIState, explain: ExplainController = .shared) {
        explain.refreshAvailability()
        guard isEnabled(row, ui: ui, explain: explain) else { return }
        // The explanation is on the information tab, so the panel opens there even if it was showing the conversation.
        ui.inspectorShown = true
        ui.inspectorPane = .info
        ui.tab = .overview
        model.userSelect([row.id])
        explain.explain(rowID: row.id, facts: row.explainFacts, definitionPath: row.explainDefinitionPath)
    }
}

/// Where the explanation is allowed to say it came from, shown under every generated text.
private let explainDisclosure = "Apple Intelligence가 이 Mac 안에서 생성했습니다. 앱이 가진 사실만 사용하며 틀릴 수 있습니다."

/// "이 서비스 설명" in the inspector's overview: the button, the state of the on-device model, and the streamed answer.
struct ExplainSection: View {
    let row: BoardRow
    @ObservedObject private var explain = ExplainController.shared

    var body: some View {
        let state = explain.state(for: row.id, fingerprint: explain.fingerprint(rowID: row.id, facts: row.explainFacts))
        let loading = state.phase == .loading
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Button { explain.explain(rowID: row.id, facts: row.explainFacts, definitionPath: row.explainDefinitionPath) } label: {
                    Label(state.explanation == nil ? "이 서비스 설명" : "다시 설명", systemImage: "sparkles")
                }
                .disabled(!explain.canExplain(rowID: row.id))
                .help(explain.availability.statusText ?? "Apple Intelligence가 이 서비스가 무엇인지 쉬운 말로 설명합니다. 데이터는 이 Mac 밖으로 나가지 않습니다.")
                if loading {
                    ProgressView().controlSize(.small)
                    Button("취소") { explain.cancel(rowID: row.id) }.controlSize(.small)
                }
                Spacer(minLength: 0)
            }
            if let status = explain.availability.statusText {
                HStack(spacing: 6) {
                    Image(systemName: "info.circle").foregroundStyle(.secondary).accessibilityHidden(true)
                    Text(status).foregroundStyle(.secondary)
                    Button("다시 확인") { explain.refreshAvailability() }.buttonStyle(.link)
                }
                .font(.caption)
                .accessibilityElement(children: .combine)
            }
            if case let .failed(message) = state.phase {
                Label(message, systemImage: "exclamationmark.triangle.fill").symbolRenderingMode(.multicolor).font(.callout)
            }
            if let explanation = state.explanation, !explanation.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text(explanation.text).font(.callout).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    if state.outdated, state.phase != .loading {
                        Label("서비스 상태가 바뀌어 이 설명은 이전 관측 기준입니다. ‘다시 설명’으로 갱신하세요.", systemImage: "clock.badge.exclamationmark").font(.caption).foregroundStyle(.orange)
                    }
                    if explanation.rewritten {
                        Text("정상·안전 여부나 삭제 가능 여부를 단정한 문장은 확인되지 않았다는 문장으로 바꿨습니다.").font(.caption).foregroundStyle(.secondary)
                    }
                    Text(explainDisclosure + (explanation.confidence.map { " 모델이 본 근거 정도: \($0.title)." } ?? "")).font(.caption).foregroundStyle(.secondary)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                .accessibilityElement(children: .combine)
                .accessibilityLabel("서비스 설명. " + explanation.text)
            }
        }
        .onChange(of: state.phase) { _, phase in
            if phase == .ready { AccessibilityNotification.Announcement("서비스 설명이 준비되었습니다").post() }
        }
        // An explanation that was made earlier is checked against the signature and definition as they are now.
        .task(id: row.explainFacts.stateFingerprint) { explain.revalidate(rowID: row.id, definitionPath: row.explainDefinitionPath) }
    }
}

/// "주의 서비스 요약", shown above the list when the 주의 필요 filter is selected. It summarises what the filter lists, over the whole
/// server scope: failed, restarted, unclassified and invalid-signature services. The definition-file problems of the banner are not
/// services, so the summary only gets their counts.
struct AttentionSummaryStrip: View {
    @ObservedObject var model: BoardModel
    @ObservedObject private var explain = ExplainController.shared

    var body: some View {
        let selection = AttentionSelector.select(model.scopedRows.map(\.attentionCandidate), definitionIssues: model.scopedDefinitionIssueCounts)
        let state = explain.attentionState(fingerprint: selection.fingerprint)
        let loading = state.phase == .loading
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Label("주의 서비스 요약", systemImage: "sparkles").font(.headline)
                Spacer(minLength: 0)
                if loading {
                    ProgressView().controlSize(.small)
                    Button("취소") { explain.cancelSummary() }.controlSize(.small)
                }
                Button(state.summary == nil ? "요약" : "다시 요약") { explain.summarize(selection) }
                    .disabled(!explain.availability.isAvailable || loading || selection.isEmpty)
                    .help(explain.availability.statusText ?? (selection.isEmpty ? "요약할 주의 서비스가 없습니다." : "실패·재시작 흔적·서명 무효·미분류 서비스를 최대 20개까지 요약합니다."))
            }
            Text(countsText(selection)).font(.caption).foregroundStyle(.secondary)
            if let status = explain.availability.statusText {
                HStack(spacing: 6) {
                    Image(systemName: "info.circle").foregroundStyle(.secondary).accessibilityHidden(true)
                    Text(status).foregroundStyle(.secondary)
                    Button("다시 확인") { explain.refreshAvailability() }.buttonStyle(.link)
                }
                .font(.caption)
                .accessibilityElement(children: .combine)
            }
            if case let .failed(message) = state.phase {
                Label(message, systemImage: "exclamationmark.triangle.fill").symbolRenderingMode(.multicolor).font(.callout)
            }
            if let summary = state.summary, !summary.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    if !summary.overview.isEmpty { Text(summary.overview.joined(separator: " ")).font(.callout).textSelection(.enabled) }
                    if !summary.priorities.isEmpty {
                        Text("먼저 볼 서비스").font(.caption.bold()).foregroundStyle(.secondary)
                        ForEach(summary.priorities) { priority in
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Button(priority.name) { select(priority.id) }.buttonStyle(.link)
                                Text(priority.reason).font(.callout)
                            }
                        }
                    }
                    if state.outdated, state.phase != .loading {
                        Label("목록이 바뀌어 이 요약은 이전 관측 기준입니다. ‘다시 요약’으로 갱신하세요.", systemImage: "clock.badge.exclamationmark").font(.caption).foregroundStyle(.orange)
                    }
                    if summary.rewritten {
                        Text("정상·안전 여부를 단정한 문장은 확인되지 않았다는 문장으로 바꿨습니다.").font(.caption).foregroundStyle(.secondary)
                    }
                    if summary.dropped {
                        Text("개수를 센 문장과 목록에 없는 서비스를 말한 문장은 지웠습니다. 개수는 위의 값을 보세요.").font(.caption).foregroundStyle(.secondary)
                    }
                    Text(explainDisclosure).font(.caption).foregroundStyle(.secondary)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                .accessibilityElement(children: .contain)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .onChange(of: state.phase) { _, phase in
            if phase == .ready { AccessibilityNotification.Announcement("주의 서비스 요약이 준비되었습니다").post() }
        }
    }

    func countsText(_ selection: AttentionSelection) -> String {
        if selection.candidateCount == 0 {
            return "요약할 실패·재시작 흔적·서명 무효·미분류 서비스가 없습니다." + (selection.staleExcluded > 0 ? " 지난 관측 \(selection.staleExcluded)개는 제외했습니다." : "")
        }
        var text = AttentionGroup.allCases.map { "\($0.title) \(selection.totals[$0, default: 0])" }.joined(separator: " · ")
        if selection.items.count < selection.candidateCount { text += " · 상위 \(selection.items.count)개만 요약" }
        if selection.staleExcluded > 0 { text += " · 지난 관측 \(selection.staleExcluded)개 제외" }
        return text
    }

    /// Opens the service by the ID it was listed with (its server and its own ID), so a service of the same name on another server is
    /// never opened in its place. A service that has left the list since is not opened.
    func select(_ id: String) {
        guard model.rows.contains(where: { $0.id == id }) else { return }
        model.userSelect([id])
    }
}

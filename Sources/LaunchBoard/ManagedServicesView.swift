import SwiftUI
import LaunchBoardCore

/// The everyday board: chosen services arranged like projects, with detail available on selection.
/// The full service inventory keeps its sortable table for diagnosis.
struct ManagedServicesView<Empty: View>: View {
    @ObservedObject var model: BoardModel
    @ObservedObject var ui: BoardUIState
    let rows: [BoardRow]
    @Binding var sortOrder: [BoardRowComparator<BoardRow>]
    let addGroup: () -> Void
    /// What shows instead of the list while there is nothing to list (the empty "내 서비스", a search without a match, a server that does not answer).
    @ViewBuilder let empty: () -> Empty
    @State private var collapsed: Set<UUID> = []

    private var groups: [ServiceGroup] {
        if model.filter.hasPrefix("group:") { return model.collections.groups.filter { $0.filter == model.filter } }
        return model.collections.groups.filter { group in rows.contains { model.inGroup($0, group) } }
    }
    private var ungrouped: [BoardRow] { rows.filter { row in !groups.contains { model.inGroup(row, $0) } } }
    private var sortKey: Binding<BoardRowComparator<BoardRow>.Key> {
        Binding(get: { sortOrder.first?.key ?? .cpuMean }, set: { key in
            sortOrder = [BoardRowComparator(key, order: key == .name ? .forward : .reverse)]
        })
    }
    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(model.filterTitle).font(.title2.bold())
                    Text(model.firstLoad ? "서비스를 확인하는 중…"
                         : "\(rows.count)개 서비스 · 실행 중 \(rows.filter { $0.current && $0.service.state == .running }.count)개 · 주의 필요 \(rows.filter(\.needsAttention).count)개")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Menu {
                    Button("서비스 선택…") { model.filter = "전체 서비스" }
                    Button("그룹 추가…", action: addGroup)
                } label: { Label("추가", systemImage: "plus") }
                .fixedSize()
            }.padding(16)
            HStack {
                Text("이름 · 상태 · 서버").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Picker("정렬", selection: sortKey) {
                    Text("CPU 1분 평균 ↓").tag(BoardRowComparator<BoardRow>.Key.cpuMean)
                    Text("현재 CPU ↓").tag(BoardRowComparator<BoardRow>.Key.cpuInterval)
                    Text("메모리 ↓").tag(BoardRowComparator<BoardRow>.Key.rss)
                    Text("이름 ↑").tag(BoardRowComparator<BoardRow>.Key.name)
                }.labelsHidden().fixedSize().accessibilityLabel("서비스 정렬")
            }.padding(.horizontal, 16).padding(.bottom, 8)
            Divider()
            if rows.isEmpty {
                empty().frame(maxHeight: .infinity)
            } else {
                List(selection: Binding(get: { model.selectedIDs }, set: { model.userSelect($0) })) {
                    ForEach(groups) { group in
                        DisclosureGroup(isExpanded: Binding(get: { !collapsed.contains(group.id) }, set: { if $0 { collapsed.remove(group.id) } else { collapsed.insert(group.id) } })) {
                            ForEach(rows.filter { model.inGroup($0, group) }) { row in serviceRow(row) }
                        } label: {
                            HStack {
                                Label(group.name, systemImage: "folder").font(.headline)
                                Spacer()
                                Text("\(rows.filter { model.inGroup($0, group) }.count)개").font(.callout).foregroundStyle(.secondary)
                            }.padding(.vertical, 6)
                        }
                    }
                    if !ungrouped.isEmpty {
                        Section(groups.isEmpty ? "서비스" : "그룹 미지정") {
                            ForEach(ungrouped) { row in serviceRow(row) }
                        }
                    }
                }.listStyle(.inset)
                .contextMenu(forSelectionType: String.self) { ids in
                    // The whole selection when the clicked row is part of it, else the clicked row alone (marking works on many rows at once).
                    let chosen = model.rows.filter { ids.contains($0.id) }
                    ServiceMenuItems(model: model, ui: ui, row: chosen.count == 1 ? chosen.first : nil, rows: chosen)
                }
            }
        }
    }
    private func serviceRow(_ row: BoardRow) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) { identity(row); measurements(row); actions(row) }
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 12) { identity(row); actions(row) }
                HStack { Spacer(minLength: 0); measurements(row) }
            }
        }
        .padding(.vertical, 8)
        .tag(row.id)
        .onTapGesture(count: 2) { model.userSelect([row.id]); ui.inspectorShown = true; ui.inspectorPane = .info }
        .accessibilityElement(children: .contain)
    }
    private func identity(_ row: BoardRow) -> some View {
            VStack(alignment: .leading, spacing: 5) {
                Text(row.name).font(.headline).lineLimit(1).truncationMode(.middle)
                HStack(spacing: 8) {
                    StateBadge(state: row.service.state)
                    Text(row.server.name).foregroundStyle(.secondary).lineLimit(1)
                    if !row.current { Text("지난 관측").foregroundStyle(.secondary) }
                }.font(.caption)
            }.frame(minWidth: 120, maxWidth: .infinity, alignment: .leading)
    }
    private func measurements(_ row: BoardRow) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .trailing, spacing: 4) {
                Text(MetricFormat.cpu(row.metrics?.cpuAverage1m)).monospacedDigit()
                Text("CPU · 1분").font(.caption2).foregroundStyle(.secondary)
            }.frame(width: 62).help(row.current ? "대표 PID의 1분 평균 CPU" : "지난 관측의 CPU")
            VStack(alignment: .trailing, spacing: 4) {
                Text(row.memoryText).monospacedDigit()
                Text("메모리").font(.caption2).foregroundStyle(.secondary)
            }.frame(width: 72)
            VStack(alignment: .trailing, spacing: 4) {
                Text(row.tcpPortsText).monospacedDigit().lineLimit(1)
                Text("TCP 포트").font(.caption2).foregroundStyle(.secondary)
            }.frame(width: 82).help(row.tcpPortsDetail)
        }
    }
    private func actions(_ row: BoardRow) -> some View {
        HStack(spacing: 12) {
            if row.server.isLocal {
                let action: ServiceAction = row.service.runtime?.pid == nil ? .start : .stop
                Button { ui.request(action, row) } label: {
                    Label(action.rawValue, systemImage: action == .start ? "play.fill" : "stop.fill").labelStyle(.iconOnly)
                }
                .buttonStyle(.borderless)
                .disabled(!ServiceCommand.enabled(action, row, model: model))
                .help("\(row.name) \(action.rawValue)…")
            }
            Menu { ServiceMenuItems(model: model, ui: ui, row: row) } label: {
                Label("서비스 동작", systemImage: "ellipsis").labelStyle(.iconOnly)
            }.menuStyle(.borderlessButton).fixedSize().help("\(row.name) 동작과 분류")
        }
    }
}

import SwiftUI
import AppKit
import LaunchBoardCore

struct BoardView: View {
    @ObservedObject var model: BoardModel
    @ObservedObject var ui: BoardUIState
    @AppStorage("recentEventsExpanded") private var eventsExpanded = true
    /// Busiest first by the one-minute mean, as REMOTE-DESIGN proposes; unknown values stay last in both directions.
    @State private var sortOrder = [BoardRowComparator<BoardRow>(.cpuMean, order: .reverse)]
    @Environment(\.openSettings) private var openSettings
    @State private var groupEditor: GroupEditorRequest?
    @State private var deletingGroup: ServiceGroup?
    @State private var deletingGroupRevision: String?
    @State private var remoteGroupEditor: RemoteGroupEditorRequest?
    @State private var deletingRemoteGroup: RemoteGroupEditorRequest?
    @State private var tableProbe = TableSelectionProbe()
    /// Installed while the server-scope popover is open: the popover's window never becomes key, so ↑↓·Return·Esc are taken here (see `scopeList`).
    @State private var scopeKeyMonitor: ScopePickerKeyMonitor?
    var selectedRemote: RemoteServer? {
        if case let .server(id) = model.scope { return model.remote(id) }
        return nil
    }

    /// The split view writes its visibility back on layout passes; a write of the same value must not publish, or the toolbar is rebuilt on
    /// every pass while the inspector animates and AppKit gives up on the layout loop.
    var sidebarVisibility: Binding<NavigationSplitViewVisibility> {
        Binding(get: { ui.sidebarVisibility }, set: { if $0 != ui.sidebarVisibility { ui.sidebarVisibility = $0 } })
    }
    var scoped: [BoardRow] { model.scopedRows }
    var displayed: [BoardRow] { model.visible.sorted(using: sortOrder) }
    /// The parents of the table while a search is typed in a grouped table; empty otherwise. A set: a refresh that reorders the lines gives the
    /// same set, so it is not mistaken for a change.
    var searchedParentIDs: Set<String> {
        guard model.grouping, !model.query.isEmpty, !model.showsManagedList else { return [] }
        return BoardNode.parentIDs(model.displayedNodes(sortOrder: sortOrder))
    }
    /// Search matches across every row in scope, ignoring the sidebar filter.
    var allMatches: Int { model.query.isEmpty ? 0 : scoped.filter(model.matches).count }
    var scopeTitle: String {
        switch model.scope {
        case .all: "전체 서버"
        case let .server(id): id == BoardModel.localDescriptorID ? model.localRef.name : model.remote(id)?.descriptor.name ?? "서버"
        }
    }
    var scopeSymbol: String {
        switch model.scope {
        case .all: "rectangle.stack"
        case let .server(id): id == BoardModel.localDescriptorID ? "desktopcomputer" : "server.rack"
        }
    }
    var sourceText: String {
        if model.demo { return "\(scopeTitle) · 합성 데모 데이터" }
        switch model.scope {
        case .all: return "전체 서버 · 10초마다 확인"
        case let .server(id):
            if id == BoardModel.localDescriptorID { return "이 Mac · 10초마다 확인" }
            guard let remote = model.remote(id) else { return scopeTitle }
            return "\(remote.descriptor.name) · \(remote.host ?? "") · 서비스 조회 전용" + (remote.hello?.capabilities.contains("groups.edit") == true ? " · 서버 그룹 편집 가능" : "")
        }
    }
    var isLocalScope: Bool { model.scope == .server(BoardModel.localDescriptorID) }
    /// First observation of the local list has not finished; counts would read as a real zero.
    var firstLoad: Bool { model.firstLoad }
    var searchingInFilter: Bool { !model.query.isEmpty && model.filter != "전체 서비스" }

    var body: some View {
        NavigationSplitView(columnVisibility: sidebarVisibility) {
            List(selection: $model.filter) {
                Section("출처") {
                    ForEach(ServiceSourceKind.allCases, id: \.self) { kind in
                        sidebar(kind.title, kind.symbol, firstLoad ? nil : scoped.filter { $0.provenance.kind == kind }.count)
                    }
                }
                Section("보관함") {
                    sidebar("전체 서비스", "square.stack.3d.up", firstLoad ? nil : scoped.count)
                    sidebar("내 서비스", "person.crop.circle.badge.checkmark", firstLoad ? nil : scoped.filter(model.isMine).count)
                        .contextMenu { Button("새 서비스 찾기…") { ui.setupShown = true } }
                    sidebar("즐겨찾기", "star", firstLoad ? nil : scoped.filter(model.isFavorite).count)
                    sidebar("주의 필요", "exclamationmark.triangle", firstLoad ? nil : scoped.filter(\.needsAttention).count)
                    sidebar("예약 작업", "clock", firstLoad ? nil : scoped.filter(\.service.scheduled).count)
                }
                Section("실행 범위") { sidebar("내 LaunchAgents", "person.crop.square", nil); sidebar("시스템 도메인", "gearshape.2", nil) }
                Section("이 앱의 그룹") {
                    ForEach(model.collections.groups) { group in
                        sidebar(group.name, "folder", firstLoad ? nil : scoped.filter { model.inGroup($0, group) }.count, tag: group.filter)
                            .contextMenu {
                                Button("이름 변경…") { groupEditor = GroupEditorRequest(group: group, revision: model.storedCollectionsRevision) }
                                Button("그룹 삭제…", role: .destructive) { deletingGroup = group; deletingGroupRevision = model.storedCollectionsRevision }
                            }
                    }
                    Button { groupEditor = GroupEditorRequest(group: nil, revision: model.storedCollectionsRevision) } label: { Label("그룹 추가…", systemImage: "folder.badge.plus") }
                        .buttonStyle(.plain)
                }
                if let remote = selectedRemote {
                    Section("\(remote.descriptor.name) 서버 그룹") {
                        switch model.remoteGroupFeeds[remote.id] {
                        case let .loaded(snapshot):
                            if snapshot.groups.isEmpty { Text("서버에 저장된 그룹 없음").foregroundStyle(.secondary) }
                            ForEach(snapshot.groups) { group in
                                sidebar(group.name, "folder.fill", group.serviceIDs.count, tag: model.remoteGroupFilter(remote.id, group.id))
                                    .contextMenu {
                                        Button("이름 변경…") { remoteGroupEditor = RemoteGroupEditorRequest(descriptorID: remote.id, group: group, revision: snapshot.revision) }
                                            .disabled(!model.canEditRemoteGroups(remote.id))
                                        Button("그룹 삭제…", role: .destructive) { deletingRemoteGroup = RemoteGroupEditorRequest(descriptorID: remote.id, group: group, revision: snapshot.revision) }
                                            .disabled(!model.canEditRemoteGroups(remote.id))
                                    }
                            }
                            Button("서버 그룹 추가…") { remoteGroupEditor = RemoteGroupEditorRequest(descriptorID: remote.id, group: nil, revision: snapshot.revision) }
                                .disabled(!model.canEditRemoteGroups(remote.id))
                        case .unsupported: Text("서버 수집기가 그룹 조회를 지원하지 않습니다.").foregroundStyle(.secondary)
                        case let .failed(message): Text(message).foregroundStyle(.secondary)
                        case .loading, .none: Text("서버 그룹 확인 중…").foregroundStyle(.secondary)
                        }
                    }
                }
                Section("서버") {
                    serverButton(.all, title: "전체 서버", symbol: "rectangle.stack", health: nil)
                    serverButton(.server(BoardModel.localDescriptorID), title: model.localRef.name, symbol: "desktopcomputer", health: model.localHealth)
                    ForEach(model.remotes) { remote in
                        serverButton(.server(remote.id), title: remote.descriptor.name, symbol: "server.rack", health: remote.health)
                    }
                }
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 170, ideal: 210, max: 260)
        } detail: {
            content
                .frame(minWidth: 300, maxWidth: .infinity, maxHeight: .infinity)
                .inspector(isPresented: $ui.inspectorShown) {
                    InspectorPanel(model: model, ui: ui)
                        .inspectorColumnWidth(min: 280, ideal: 360, max: 480)
                }
                .toolbar {
                    ToolbarItemGroup(placement: .primaryAction) {
                        // Menu and Picker controls in the macOS 26 toolbar drop their title text (an empty capsule), while a Button keeps it:
                        // the current scope is the Button's title and a popover lists the same choices with a checkmark.
                        Button { ui.toggleScopePicker() } label: {
                            Text("\(Image(systemName: scopeSymbol)) \(scopeTitle) \(Image(systemName: "chevron.down"))")
                        }
                        .accessibilityLabel("서버 범위")
                        .accessibilityValue(scopeTitle)
                        .help("표시할 서버를 고릅니다 (\(AppShortcut.serverScope.display))")
                        .popover(isPresented: $ui.scopePickerShown, arrowEdge: .bottom) { scopeList }
                        Button { model.refreshAll() } label: { Label("새로고침", systemImage: "arrow.clockwise") }
                            .disabled(model.busy).help("서비스 상태와 서버 연결 새로고침 (⌘R)")
                        Button { model.grouping.toggle() } label: {
                            Label("묶어 보기", systemImage: "rectangle.3.group").symbolVariant(model.grouping ? .fill : .none)
                        }
                        .disabled(!model.groupingAvailable)
                        .accessibilityLabel("묶어 보기")
                        .accessibilityValue(GroupingControl.value(available: model.groupingAvailable, on: model.grouping))
                        .help(GroupingControl.help(available: model.groupingAvailable))
                        ChatToolbarButton(ui: ui)
                        Button { ui.toggleInspector() } label: { Label(ui.inspectorShown ? "인스펙터 가리기" : "인스펙터 보기", systemImage: "sidebar.trailing") }
                            .help(ui.inspectorShown ? "인스펙터 가리기 (\(AppShortcut.inspector.display))" : "인스펙터 보기 (\(AppShortcut.inspector.display))")
                    }
                }
        }
        .navigationTitle("\(scopeTitle) · \(model.filterTitle)" + (model.query.isEmpty ? "" : " · ‘\(model.query)’ 검색"))
        .navigationSubtitle(sourceText)
        .searchable(text: $model.query, isPresented: $ui.searchPresented, placement: .toolbar, prompt: "‘\(model.filterTitle)’에서 검색")
        // Any change in the shown rows (filter, search, scope, unfavoriting, refresh) re-checks the selection,
        // so menus never act on a row that is no longer visible.
        .onChange(of: displayed.map(\.id)) { _, _ in model.keepSelection(visible: displayed) }
        .onChange(of: model.selection) { _, id in ui.tab = ui.tab(afterSelecting: id); model.resetLog(); ExplainController.shared.selectionChanged(to: id) }
        // The popover closing (Esc, a click outside, Return) releases the key monitor at once, without waiting for the popover's disappearance.
        .onChange(of: ui.scopePickerShown) { _, shown in if !shown { scopeKeyMonitor?.stop(); scopeKeyMonitor = nil } }
        // A new search term opens every folded line that holds a match; emptying it leaves them as they are. A refresh while searching opens
        // only the lines that appeared (the two are watched apart, and the parents as a set, so a reordering is not a change).
        .onChange(of: model.query) { _, query in ui.searchQueryChanged(query, parentIDs: searchedParentIDs) }
        .onChange(of: searchedParentIDs) { old, new in ui.openNewParents(query: model.query, previous: old, current: new) }
        .sheet(isPresented: $ui.issuesShown) { IssuesSheet(model: model) }
        .sheet(isPresented: $ui.setupShown) { SetupAssistantSheet(model: model, scopeName: scopeTitle) }
        .sheet(item: $ui.trustTarget) { target in TrustSheet(model: model, descriptorID: target.id) }
        .sheet(item: $groupEditor) { request in GroupEditorView(model: model, group: request.group, revision: request.revision) }
        .sheet(item: $remoteGroupEditor) { request in RemoteGroupEditorView(model: model, request: request) }
        .confirmationDialog("서버 그룹을 삭제할까요?", isPresented: Binding(get: { deletingRemoteGroup != nil }, set: { if !$0 { deletingRemoteGroup = nil } }), presenting: deletingRemoteGroup) { request in
            if let group = request.group {
                Button("서버 그룹 삭제", role: .destructive) { model.editRemoteGroup(request.descriptorID, .delete(id: group.id), expectedRevision: request.revision); deletingRemoteGroup = nil }
            }
        } message: { _ in Text("서버에 저장된 그룹 분류를 삭제합니다. 실제 서비스는 삭제하지 않습니다.") }
        .confirmationDialog("‘\(deletingGroup?.name ?? "")’ 그룹을 삭제할까요?", isPresented: Binding(get: { deletingGroup != nil }, set: { if !$0 { deletingGroup = nil } }), presenting: deletingGroup) { group in
            Button("그룹 삭제", role: .destructive) { model.deleteGroup(group, expectedRevision: deletingGroupRevision); deletingGroup = nil; deletingGroupRevision = nil }
        } message: { _ in Text("그룹 분류만 삭제합니다. 서비스와 ‘내 서비스’ 지정은 유지됩니다.") }
        .onChange(of: model.notice) { _, notice in
            if let notice { AccessibilityNotification.Announcement(notice).post() }
        }
        .alert(ui.pending?.title ?? "", isPresented: Binding(get: { ui.pending != nil }, set: { if !$0 { ui.pending = nil } }), presenting: ui.pending) { request in
            Button("취소", role: .cancel) { ui.pending = nil }
            // Deliberately chosen by the person, so no destructive role; Return confirms.
            Button(request.action.rawValue) { model.perform(request.action, request.row); ui.pending = nil }
        } message: { request in
            Text(request.message)
        }
    }

    var content: some View {
        VStack(spacing: 0) {
            if let error = model.error, model.scope == .all || isLocalScope {
                Banner(text: model.lastRefresh.map { "이 Mac: \(error) 마지막 성공 \($0.formatted(date: .omitted, time: .standard))" } ?? "이 Mac: \(error)", kind: .error, action: ("다시 시도", { model.refresh() }))
            }
            if let warning = model.warning, model.scope == .all || isLocalScope {
                Banner(text: warning, kind: model.issues.contains(where: \.isWarning) ? .warning : .info, action: model.issues.isEmpty ? nil : ("항목 보기", { ui.issuesShown = true }))
            }
            if model.demo { Banner(text: "데모 모드 · 서버·서비스·부하 수치가 모두 합성 데이터이며 연결과 서비스 제어를 하지 않습니다.", kind: .info) }
            if let error = model.collectionError { Banner(text: error, kind: .error) }
            if let notice = model.scopeReturnNotice { Banner(text: notice, kind: .info) }
            serverBanners
            if searchingInFilter {
                Banner(text: "‘\(model.filterTitle)’ 안에서 검색 중 · 이 범위 전체에서 \(allMatches)개 일치", kind: .info, action: ("전체에서 검색", { model.filter = "전체 서비스" }))
            }
            if model.filter == "내 LaunchAgents", model.scope != .server(BoardModel.localDescriptorID), !model.remotes.isEmpty {
                Banner(text: "원격 Mac은 정의 파일 위치를 공유하지 않아 이 범위에는 이 Mac의 서비스만 표시합니다.", kind: .info)
            }
            if model.filter == ServiceSourceKind.unclassified.title {
                let legacy = scoped.filter { $0.provenance.kind == .unclassified && $0.provenance.legacyCollector }.count
                Banner(text: "정의가 없거나 읽지 못했거나 근거가 부족해 출처를 판단하지 않은 서비스입니다. 이름이나 도메인만으로 추정하지 않습니다. 상세나 우클릭 메뉴에서 직접 지정할 수 있습니다."
                       + (legacy > 0 ? " 이 중 \(legacy)개는 구버전 수집기가 세부 출처를 보내지 않은 항목입니다." : ""), kind: .info)
            }
            if model.filter.hasPrefix("server-group:"), let remote = selectedRemote {
                if case let .failed(message)? = model.remoteGroupFeeds[remote.id] {
                    Banner(text: message, kind: .warning, action: ("다시 연결", { model.retry(remote.id) }))
                }
            }
            if model.filter == ServiceSourceKind.launched.title || model.filter == ServiceSourceKind.appInstalled.title {
                let unclassified = scoped.filter { $0.provenance.kind == .unclassified }.count
                if unclassified > 0 {
                    Banner(text: "미분류 \(unclassified)개는 이 목록에 포함되지 않습니다. 구버전 수집기나 정의 없는 서비스, 근거가 부족한 서비스일 수 있습니다.", kind: .info,
                           action: ("미분류 보기", { model.filter = ServiceSourceKind.unclassified.title }))
                }
            }
            if model.filter == "주의 필요" { AttentionSummaryStrip(model: model); Divider() }
            if model.showsManagedList {
                ManagedServicesView(model: model, ui: ui, rows: displayed, sortOrder: $sortOrder, addGroup: { groupEditor = GroupEditorRequest(group: nil, revision: model.storedCollectionsRevision) },
                                    empty: { emptyState })
            } else { table }
            Divider()
            DisclosureGroup(isExpanded: $eventsExpanded) {
                VStack(alignment: .leading, spacing: 6) {
                    let events = model.scopedEvents
                    if events.isEmpty {
                        Text(model.scope == .all ? "상태 변경, 서버 연결 변화와 직접 실행한 작업이 여기에 표시됩니다." : "이 서버의 상태 변경·연결 변화와 직접 실행한 작업이 여기에 표시됩니다.").foregroundStyle(.secondary)
                    } else {
                        // ‘전체 서버’ names each event's server first (persona round 1, item 5); one server's scope lists that server's events only.
                        ForEach(events.prefix(3)) { event in
                            HStack(spacing: 8) {
                                Text(event.date, style: .time).monospacedDigit().foregroundStyle(.secondary)
                                if event.outcome.isProblem { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).accessibilityLabel(event.outcome.rawValue) }
                                Text(model.eventText(event)).lineLimit(1).truncationMode(.middle)
                            }
                            .accessibilityElement(children: .combine)
                        }
                    }
                }
                .font(.callout).frame(maxWidth: .infinity, alignment: .leading).padding(.top, 6)
            } label: {
                Text("최근 이벤트 · 현재 세션").font(.headline)
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            Divider()
            statusBar
        }
    }

    /// Per-server problems, each with its own freshness. A remote outage never claims the services stopped.
    @ViewBuilder var serverBanners: some View {
        if !model.demo, model.scope == .all || isLocalScope {
            if model.mode == .collector, model.localHealth.needsAttention {
                Banner(text: "이 Mac 수집기: \(model.localHealth.title). \(model.localHealth.detail ?? "") 이 Mac의 목록은 마지막 관측이며 부하 지표와 제어는 연결이 회복될 때까지 사용하지 않습니다.", kind: .error,
                       action: ("다시 시도", { model.retry(BoardModel.localDescriptorID) }), secondary: ("설정…", { openSettings() }))
            } else if model.mode == .localOnly {
                Banner(text: "로컬 단독 관측 · 수집기를 사용하지 않아 앱을 종료하면 관측도 멈추고 부하 이력과 구간 CPU가 없습니다.", kind: .info, action: ("설정…", { openSettings() }))
            }
        }
        if let serversError = model.serversError { Banner(text: serversError, kind: .error) }
        ForEach(model.remotes.filter { remote in remote.health.needsAttention && (model.scope == .all || model.scope == .server(remote.id)) }) { remote in
            remoteBanner(remote)
        }
    }

    @ViewBuilder func remoteBanner(_ remote: RemoteServer) -> some View {
        switch remote.health {
        case .needsTrust:
            Banner(text: "\(remote.descriptor.name): 처음 연결한 서버입니다. 신원을 확인하기 전에는 서비스 목록을 표시하지 않습니다.", kind: .warning,
                   action: ("신원 확인…", { ui.trustTarget = TrustTarget(id: remote.id) }))
        case .identityMismatch:
            Banner(text: "\(remote.descriptor.name): \(remote.health.detail ?? remote.health.title)", kind: .error, action: ("설정…", { openSettings() }))
        default:
            let last = remote.observedLocal.map { "마지막 관측 \($0.formatted(date: .omitted, time: .standard)) (\(MetricFormat.age($0)))" } ?? "관측 기록 없음"
            Banner(text: "\(remote.descriptor.name): \(remote.health.title) · \(last). 표시된 행은 지난 관측이며 서비스가 멈췄다는 뜻이 아닙니다. \(remote.health.detail ?? "")",
                   kind: remote.health == .connecting ? .info : .warning, action: ("다시 시도", { model.retry(remote.id) }))
        }
    }

    /// The table's sort order is the list's (`BoardRow` comparators), carried over to the lines of the grouped table and back.
    var tableSortOrder: Binding<[BoardRowComparator<BoardNode>]> {
        Binding(get: { sortOrder.map { $0.retargeted() } }, set: { sortOrder = $0.map { $0.retargeted() } })
    }

    /// Selecting lines selects service rows only: a parent stands for its children (see `BoardNodeSelection`).
    func nodeSelection(_ nodes: [BoardNode]) -> Binding<Set<String>> {
        Binding(get: { model.highlightedNodeIDs(in: nodes) }, set: { reported in
            // An empty report is checked against the table's own selection (see `TableSelectionProbe`); the rows map to lines top to bottom.
            let lines = BoardNode.visibleLines(nodes, expanded: ui.expandedParents)
            model.userSelect(nodeIDs: reported, in: nodes, tableNow: {
                tableProbe.selectedRows().map { Set($0.compactMap { lines.indices.contains($0) ? lines[$0].id : nil }) }
            })
        })
    }

    /// Open or folded, kept for the session in `ui`. A write of the value already held is not published.
    func expansion(of node: BoardNode) -> Binding<Bool> {
        Binding(get: { ui.expandedParents.contains(node.id) }, set: { open in
            guard open != ui.expandedParents.contains(node.id) else { return }
            if open { ui.expandedParents.insert(node.id) } else { ui.expandedParents.remove(node.id) }
        })
    }

    @ViewBuilder var table: some View {
        let nodes = model.displayedNodes(sortOrder: sortOrder)
        Table(of: BoardNode.self, selection: nodeSelection(nodes), sortOrder: tableSortOrder) {
            TableColumn("서비스", sortUsing: BoardRowComparator<BoardNode>(.name)) { node in
                if let row = node.row {
                    HStack(spacing: 8) {
                        Image(systemName: row.service.scheduled ? "clock" : "server.rack").foregroundStyle(.tint).accessibilityHidden(true)
                        Text(row.name).lineLimit(1).truncationMode(.middle).help(row.service.label)
                        if model.isFavorite(row) { Image(systemName: "star.fill").font(.caption).foregroundStyle(.yellow).accessibilityHidden(true) }
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel([row.name, row.service.scheduled ? "예약 작업" : nil, model.isFavorite(row) ? "즐겨찾기" : nil].compactMap { $0 }.joined(separator: ", "))
                } else if let parent = node.parent {
                    HStack(spacing: 8) {
                        Image(systemName: parent.symbol).foregroundStyle(.tint).accessibilityHidden(true)
                        Text(parent.title).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                        Text(parent.countText).font(.callout).foregroundStyle(.secondary).lineLimit(1).fixedSize()
                    }
                    .help(parent.help)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(parent.accessibilityLabel)
                }
            }
            .width(min: 100, ideal: model.grouping ? 170 : 160)
            TableColumn("서버", sortUsing: BoardRowComparator<BoardNode>(.server)) { node in
                if let row = node.row {
                    serverCell(row.server, current: row.current, observedAt: row.observedAt)
                } else if let parent = node.parent {
                    serverCell(parent.server, current: parent.current, observedAt: nil)
                }
            }
            .width(min: 60, ideal: 88)
            TableColumn("출처", sortUsing: BoardRowComparator<BoardNode>(.origin)) { node in
                if let row = node.row { OriginBadge(provenance: row.provenance) }
                else if let provenance = node.parent?.provenance { OriginBadge(provenance: provenance) }
            }
            .width(min: 80, ideal: 150)
            // A parent's badge is longer than a state ("실행 2/3 · 주의 1"), and a parent's name carries its count, so both columns open wider while the table is grouped.
            TableColumn("실행", sortUsing: BoardRowComparator<BoardNode>(.state)) { node in
                if let row = node.row { StateBadge(state: row.service.state).opacity(row.current ? 1 : 0.6) }
                else if let parent = node.parent { GroupSummaryBadge(summary: parent.summary, current: parent.current) }
            }
            .width(min: 72, ideal: model.grouping ? 140 : 84)
            TableColumn("CPU", sortUsing: BoardRowComparator<BoardNode>(.cpuInterval, order: .reverse)) { node in
                if let row = node.row { MetricCell(text: MetricFormat.cpu(row.metrics?.cpuPercent), current: row.current, help: cpuHelp(row)) }
                else if let parent = node.parent { MetricCell(text: MetricFormat.cpu(parent.summary.cpuInterval), current: parent.current, help: parent.totalHelp(.cpuInterval)) }
            }
            .width(min: 48, ideal: 60)
            TableColumn("1분 평균", sortUsing: BoardRowComparator<BoardNode>(.cpuMean, order: .reverse)) { node in
                if let row = node.row {
                    MetricCell(text: MetricFormat.cpu(row.metrics?.cpuAverage1m), current: row.current,
                               help: row.metrics.map { "최근 60초 중 \(MetricFormat.wholeSeconds($0.cpuCoverage1mSeconds) ?? 0)초 측정 · 최대 \(MetricFormat.cpu($0.cpuMax1m))" } ?? cpuHelp(row))
                } else if let parent = node.parent {
                    MetricCell(text: MetricFormat.cpu(parent.summary.cpuMean), current: parent.current, help: parent.totalHelp(.cpuMean))
                }
            }
            .width(min: 56, ideal: 68)
            TableColumn("메모리", sortUsing: BoardRowComparator<BoardNode>(.rss, order: .reverse)) { node in
                if let row = node.row { MetricCell(text: MetricFormat.memory(bytes: row.metrics?.rssBytes.map { Double($0) }), current: row.current, help: "주 프로세스 RSS · 자식 프로세스 제외") }
                else if let parent = node.parent { MetricCell(text: MetricFormat.memory(bytes: parent.summary.rssBytes), current: parent.current, help: parent.totalHelp(.memory)) }
            }
            .width(min: 60, ideal: 76)
            TableColumn("PID", sortUsing: BoardRowComparator<BoardNode>(.pid)) { node in
                if let row = node.row {
                    Text(row.service.runtime?.pid.map(String.init) ?? "—").monospacedDigit().foregroundStyle(.secondary)
                        .accessibilityLabel(row.service.runtime?.pid.map { "PID \($0)" } ?? "PID 없음")
                }
            }
            .width(min: 40, ideal: 52)
            TableColumn("TCP 포트") { node in
                if let row = node.row {
                    Text(row.tcpPortsText).monospacedDigit().lineLimit(1).opacity(row.current ? 1 : 0.6)
                        .help((row.current ? "" : "지난 관측 · ") + row.tcpPortsDetail + "\n대표 PID의 TCP LISTEN만 표시합니다. 자식 프로세스·UDP는 제외됩니다.")
                }
            }.width(min: 70, ideal: 90)
            TableColumn("도메인", sortUsing: BoardRowComparator<BoardNode>(.domain)) { node in
                if let row = node.row { Text(row.service.domain).foregroundStyle(.secondary).lineLimit(1) }
            }
            .width(min: 56, ideal: 72)
        } rows: {
            ForEach(nodes) { node in
                if let children = node.children {
                    DisclosureTableRow(node, isExpanded: expansion(of: node)) { ForEach(children) { TableRow($0) } }
                } else {
                    TableRow(node)
                }
            }
        }
        .contextMenu(forSelectionType: String.self) { ids in
            // The rows the menu was opened for: the whole selection when the clicked row is part of it, else the clicked row alone. A parent
            // stands for its children, so the bulk "내 서비스" command works on the whole app.
            let chosen = BoardNodeSelection.rows(ofNodeIDs: ids, in: nodes, among: model.rows)
            ServiceMenuItems(model: model, ui: ui, row: chosen.count == 1 ? chosen.first : nil, rows: chosen)
        }
        .background(TableSelectionProbeView(probe: tableProbe))
        .overlay { emptyState }
    }

    /// Server cell of a row or a parent: the name, with the clock mark when the feed is a last observation.
    func serverCell(_ server: ServerRef, current: Bool, observedAt: Date?) -> some View {
        HStack(spacing: 4) {
            if !current { Image(systemName: "clock.badge.exclamationmark").foregroundStyle(.orange).accessibilityHidden(true) }
            Text(server.name).lineLimit(1).foregroundStyle(.secondary)
        }
        .help(current ? (server.host ?? server.name) : "지난 관측 \(observedAt?.formatted(date: .omitted, time: .standard) ?? "—") · 현재 상태가 아닐 수 있음")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(current ? "서버 \(server.name)" : "서버 \(server.name), 지난 관측")
    }

    /// Why a CPU cell is empty, so "—" never reads as idle.
    func cpuHelp(_ row: BoardRow) -> String {
        if let metrics = row.metrics {
            switch metrics.cpuQuality {
            case .valid: return "구간 CPU · 코어 1개 = 100% · 주 PID만, 자식 프로세스 제외"
            case .first: return "첫 표본이라 아직 구간 CPU가 없습니다."
            case .gap: return "표본 사이 간격이 길어(잠자기·수집 누락) 계산하지 않았습니다."
            case .reset: return "프로세스가 바뀌어 다시 측정을 시작했습니다."
            case .unavailable: return "프로세스 정보를 읽지 못했습니다."
            }
        }
        if row.service.runtime?.pid == nil { return "실행 중이 아닙니다." }
        if row.server.isLocal {
            switch model.mode {
            case .localOnly: return "수집기를 사용하지 않아 구간 CPU가 없습니다. ps 값은 인스펙터에 따로 표시합니다."
            case .collector: return model.localHealth == .ok ? "수집기 표본을 기다리는 중입니다." : "수집기에 연결되지 않아 표시하지 않습니다."
            default: return "측정값 없음"
            }
        }
        return "측정값 없음"
    }

    @ViewBuilder var emptyState: some View {
        if displayed.isEmpty {
            if case let .server(id) = model.scope, let remote = model.remote(id), !remote.health.showsRows || remote.snapshot == nil {
                ContentUnavailableView {
                    Label("\(remote.descriptor.name): \(remote.health.title)", systemImage: remote.health.symbol)
                } description: {
                    Text(remote.health.detail ?? "아직 이 서버의 관측이 없습니다.")
                } actions: {
                    if case .needsTrust = remote.health { Button("신원 확인…") { ui.trustTarget = TrustTarget(id: remote.id) } }
                    else { Button("다시 시도") { model.retry(remote.id) } }
                }
            } else if isLocalScope, model.mode == .collector, model.localSnapshot == nil, model.localHealth.needsAttention {
                // A configured collector that does not answer: no fallback list from this app.
                ContentUnavailableView {
                    Label("이 Mac 수집기: \(model.localHealth.title)", systemImage: model.localHealth.symbol)
                } description: {
                    Text(model.localHealth.detail ?? "")
                } actions: {
                    Button("다시 시도") { model.retry(BoardModel.localDescriptorID) }
                }
            } else if firstLoad {
                ProgressView(model.demo ? "합성 데이터를 불러오는 중…" : "이 Mac의 서비스를 확인하는 중…")
            } else if model.error != nil && model.services.isEmpty && isLocalScope {
                ContentUnavailableView {
                    Label("서비스 상태를 읽지 못했습니다", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(model.error ?? "")
                } actions: {
                    Button("다시 시도") { model.refresh() }.disabled(model.busy)
                }
            } else if !model.query.isEmpty {
                ContentUnavailableView {
                    Label("‘\(model.query)’ 결과 없음", systemImage: "magnifyingglass")
                } description: {
                    Text(searchingInFilter ? "‘\(model.filterTitle)’에 일치하는 서비스가 없습니다. 이 범위 전체에서는 \(allMatches)개가 일치합니다." : "검색어를 확인하세요.")
                } actions: {
                    if searchingInFilter && allMatches > 0 { Button("전체 서비스에서 검색") { model.filter = "전체 서비스" } }
                }
            } else if model.showsMyServicesEmptyState {
                MyServicesEmptyView(scopeName: scopeTitle, counts: model.categoryCounts, choose: { model.showCategory($0) }) {
                    Button { ui.setupShown = true } label: { Label("도우미로 찾기…", systemImage: "sparkles").frame(minWidth: 118) }
                        .buttonStyle(.borderedProminent)
                        .accessibilityLabel("도우미로 새 서비스 찾기")
                        .help("내 서비스로 표시할 만한 서비스를 모아 보여 줍니다. 추가는 직접 고릅니다.")
                }
            } else if model.filter.hasPrefix("group:") {
                ContentUnavailableView("이 그룹에 서비스가 없습니다", systemImage: "folder", description: Text("전체 서비스에서 항목을 우클릭하거나 인스펙터의 분류 메뉴를 사용해 그룹에 넣으세요. 선택한 서버 범위가 적용됩니다."))
            } else if model.filter == "즐겨찾기" {
                ContentUnavailableView("즐겨찾기 없음", systemImage: "star", description: Text("서비스 상세의 별 버튼이나 서비스 메뉴에서 추가하세요."))
            } else if model.filter == "주의 필요" {
                ContentUnavailableView("주의 필요 서비스 없음", systemImage: "checkmark.circle", description: Text("실패·재시작 흔적·서명 무효·미분류 서비스가 없습니다. 지난 관측은 제외했고 실행 상태와 출처만 보며 서비스 건강 상태는 별도로 확인하지 않습니다."))
            } else {
                ContentUnavailableView {
                    Label("이 범위에 서비스가 없습니다", systemImage: "server.rack")
                } description: {
                    Text("다른 분류나 서버를 선택하거나 새로고침하세요. 구버전 원격 수집기의 서비스는 미분류에 표시됩니다.")
                }
            }
        }
    }

    var statusBar: some View {
        HStack {
            if !firstLoad { Text(countText).lineLimit(1).truncationMode(.middle) }
            Spacer()
            if model.busy { ProgressView().controlSize(.small) }
            Text(freshnessText).lineLimit(1).help(ObservationHelp.freshness)
        }
        .font(.callout).foregroundStyle(.secondary)
        .padding(.horizontal, 12).padding(.vertical, 6)
        .accessibilityElement(children: .combine)
    }

    /// Freshness of what the current scope shows, per server; never the overall refresh time for a remote Mac.
    var freshnessText: String {
        switch model.scope {
        case .all:
            return FreshnessText.all(local: model.lastRefresh, localHealth: model.localHealth, localFailed: model.localReadFailed,
                                     remotes: model.remotes.map { FreshnessText.Remote(name: $0.descriptor.name, health: $0.health, observed: $0.observedLocal) })
        case let .server(id):
            if id == BoardModel.localDescriptorID {
                return model.lastRefresh.map { "마지막 확인 \($0.formatted(date: .omitted, time: .standard))" } ?? (model.error == nil ? "상태 확인 중…" : "확인 실패")
            }
            guard let remote = model.remote(id) else { return "" }
            return remote.observedLocal.map { "\(remote.health.title) · 마지막 관측 \($0.formatted(date: .omitted, time: .standard))" } ?? remote.health.title
        }
    }

    /// States exactly which set the numbers describe.
    var countText: String {
        var parts = ["\(displayed.count)개 표시"]
        if model.filter != "전체 서비스" || !model.query.isEmpty { parts.append("이 범위 \(scoped.count)개 중") }
        let stale = displayed.filter { !$0.current }.count
        if stale > 0 { parts.append("지난 관측 \(stale)개") }
        return parts.joined(separator: " · ")
    }

    func sidebar(_ title: String, _ symbol: String, _ count: Int?, tag: String? = nil) -> some View {
        HStack {
            Label(title, systemImage: symbol)
            Spacer()
            if let count { Text("\(count)").foregroundStyle(.secondary).monospacedDigit() }
        }
        .tag(tag ?? title)
        .accessibilityElement(children: .combine)
    }

    /// Choices of the toolbar server-scope button; the same scopes as the sidebar ‘서버’ section. Both keep the category and the search
    /// (`BoardModel.selectServer`), so a filter and a server can be combined.
    /// The choices in popover order, as the sidebar's ‘서버’ section lists them.
    var scopeChoices: [(scope: ServerScope, title: String, symbol: String)] {
        [(.all, "전체 서버", "rectangle.stack"), (.server(BoardModel.localDescriptorID), model.localRef.name, "desktopcomputer")]
            + model.remotes.map { (.server($0.id), $0.descriptor.name, "server.rack") }
    }
    /// The popover is a radio group (persona round 1, item 3): each choice is an `AXRadioButton` whose description is the server's name and whose
    /// value says which one is chosen. (A SwiftUI `Button` here carried its name only in `AXAttributedDescription`, which scripting does not
    /// read.) The keyboard: a SwiftUI popover opened from a toolbar button or a menu command never becomes the key window, so ↑↓, Return,
    /// Space and Esc are taken by `ScopePickerKeyMonitor` while it is open — ↑↓ move the scope (each server shows as the walk passes it, as the
    /// sidebar does), Return·Space·Esc close it. A click chooses and closes.
    var scopeList: some View {
        let choices = scopeChoices
        return VStack(alignment: .leading, spacing: 6) {
            Picker("서버 범위", selection: scopeSelection) {
                ForEach(Array(choices.enumerated()), id: \.offset) { _, choice in Label(choice.title, systemImage: choice.symbol).tag(choice.scope) }
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()
            Text("↑↓ 이동 · Return 또는 클릭으로 선택 · Esc 닫기").font(.caption).foregroundStyle(.secondary)
        }
        .padding(10)
        .frame(minWidth: 200)
        .onAppear {
            scopeKeyMonitor?.stop()
            // The popover opens from the board window (toolbar button or ⌃⌘S), so the key window at this moment is the board window.
            scopeKeyMonitor = ScopePickerKeyMonitor(isShown: { ui.scopePickerShown }, choices: { scopeChoices.map(\.scope) }, current: { model.scope },
                                                    choose: { model.selectServer($0) }, close: { ui.scopePickerShown = false }, board: NSApp.keyWindow)
        }
        .onDisappear { scopeKeyMonitor?.stop(); scopeKeyMonitor = nil }
    }

    /// The radio group's value: a click applies the scope and closes the popover.
    var scopeSelection: Binding<ServerScope> {
        Binding(get: { model.scope }, set: { chosen in
            if chosen != model.scope { model.selectServer(chosen) }
            ui.scopePickerShown = false
        })
    }

    func serverButton(_ scope: ServerScope, title: String, symbol: String, health: ServerHealth?) -> some View {
        // Choosing a server also shows its information when the inspector is open; the "전체 서버" row has no single server to show.
        Button {
            model.selectServer(scope)
            if case let .server(id) = scope { model.inspectServer(id) }
        } label: {
            HStack {
                Label(title, systemImage: symbol)
                Spacer()
                if let health, health != .ok {
                    Image(systemName: health.symbol).foregroundStyle(health.needsAttention ? Color.orange : Color.secondary)
                        .help(health.title + (health.detail.map { " · " + $0 } ?? ""))
                }
                if model.scope == scope { Image(systemName: "checkmark").foregroundStyle(.tint).accessibilityHidden(true) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .selectionDisabled()
        .contextMenu {
            if case let .server(id) = scope { Button("정보") { ui.showServerInfo(id, model: model) } }
        }
        .accessibilityLabel([title, health.map(\.title), model.scope == scope ? "선택된 서버 범위" : nil].compactMap { $0 }.joined(separator: ", "))
    }
}

/// Numeric cell. Values from a stale feed are dimmed and marked so they do not read as current.
struct MetricCell: View {
    let text: String
    let current: Bool
    let help: String
    var body: some View {
        Text(text).monospacedDigit().foregroundStyle(current ? .primary : .secondary)
            .frame(maxWidth: .infinity, alignment: .trailing)
            .help(current ? help : "지난 관측 값 · " + help)
            .accessibilityLabel(text == "—" ? "값 없음" : (current ? text : "지난 관측 \(text)"))
    }
}

struct TrustTarget: Identifiable { let id: UUID }

/// First-contact confirmation. Shows what the server says about itself; the person decides. Concerns keep Cancel as the default.
struct TrustSheet: View {
    @ObservedObject var model: BoardModel
    let descriptorID: UUID
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let remote = model.remote(descriptorID), case let .needsTrust(hello, _) = remote.health {
                // Re-evaluated against the current configuration, not the list captured at first contact.
                let concerns = model.trustConcerns(descriptorID, hello: hello)
                let blocked = concerns.contains(where: \.blocksTrust)
                Text("‘\(remote.descriptor.name)’ 서버를 신뢰할까요?").font(.title3.bold())
                Text("SSH 호스트 키는 known_hosts로 이미 확인됐습니다. 이어서 응답한 Launch Board 수집기의 서버 ID를 이 항목에 고정합니다. 이후 ID가 바뀌면 자동으로 받아들이지 않습니다.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Form {
                    LabeledContent("SSH 대상", value: remote.host ?? "—")
                    LabeledContent("서버 ID", value: hello.server.serverID.description)
                    LabeledContent("호스트 이름", value: hello.server.hostName)
                    LabeledContent("계정", value: "\(hello.server.userName) (uid \(hello.server.uid))")
                    LabeledContent("도메인", value: hello.server.domain)
                    LabeledContent("세션", value: hello.server.launchdSession ?? "알 수 없음")
                    LabeledContent("OS", value: hello.server.osVersion)
                    LabeledContent("수집기", value: "\(hello.collector.version) · 프로토콜 \(hello.protocolVersion) · 서비스 제어 읽기 전용 \(hello.readOnly ? "예" : "아니오")")
                }
                .formStyle(.grouped).textSelection(.enabled)
                if !concerns.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(concerns, id: \.self) { concern in
                            Label(concern.message, systemImage: concern.blocksTrust ? "xmark.octagon.fill" : "exclamationmark.triangle.fill").symbolRenderingMode(.multicolor)
                        }
                        if blocked { Text("같은 서버가 두 번 표시되지 않도록 이 신원은 신뢰할 수 없습니다. 기존 항목을 정리한 뒤 다시 연결하세요.").foregroundStyle(.secondary) }
                    }
                    .font(.callout)
                }
                HStack {
                    Spacer()
                    if blocked {
                        // The same server would be shown twice; the person removes or edits the other entry first.
                        Button("닫기") { dismiss() }.keyboardShortcut(.defaultAction)
                    } else if concerns.isEmpty {
                        Button("취소", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                        Button("이 서버 신뢰") { model.trust(descriptorID, hello: hello); dismiss() }.keyboardShortcut(.defaultAction)
                    } else {
                        Button("그래도 신뢰") { model.trust(descriptorID, hello: hello); dismiss() }
                        Button("취소", role: .cancel) { dismiss() }.keyboardShortcut(.defaultAction)
                    }
                }
            } else {
                Text("확인할 서버 신원이 없습니다.").foregroundStyle(.secondary)
                HStack { Spacer(); Button("닫기") { dismiss() }.keyboardShortcut(.defaultAction) }
            }
        }
        .padding(20)
        .frame(width: 500)
    }
}

/// The status bar of ‘전체 서버’: this Mac's last check and every remote Mac's last observation, each on its own (persona round 1, item 5; D-0028).
/// A server that is not connected (`.ok`) shows its state, and an older observation it still holds is named "지난 관측" — so a last observation
/// never reads as current (Codex round 1, Medium 2). More than three remotes fold into counts (connected, connecting, attention) and the
/// oldest observation among them; "모두 연결" is said only when every remote is `.ok`.
enum FreshnessText {
    struct Remote { let name: String; let health: ServerHealth; let observed: Date? }
    static let foldAbove = 3
    /// `localFailed`: this app's own read of the local list failed (local-only mode, the error banner above the list): the time it still holds
    /// is a last observation, not a current one (Codex round 2).
    static func all(local: Date?, localHealth: ServerHealth, localFailed: Bool = false, remotes: [Remote]) -> String {
        var parts: [String]
        if localFailed { parts = ["이 Mac 확인 실패" + (local.map { " (지난 관측 \(time($0)))" } ?? "")] }
        else if localHealth.needsAttention { parts = ["이 Mac \(localHealth.title)" + (local.map { " (지난 관측 \(time($0)))" } ?? "")] }
        else { parts = [local.map { "이 Mac \(time($0))" } ?? "이 Mac 확인 중…"] }
        if remotes.count > foldAbove {
            let connecting = remotes.filter { $0.health == .connecting }.count
            let problems = remotes.filter { $0.health.needsAttention }.count
            if connecting == 0 && problems == 0 { parts.append("원격 \(remotes.count)대 모두 연결") }
            else {
                parts.append("원격 \(remotes.count)대 중" + (connecting > 0 ? " 연결 중 \(connecting)대" : "") + (connecting > 0 && problems > 0 ? " ·" : "") + (problems > 0 ? " 주의 \(problems)대" : ""))
            }
            parts.append(remotes.compactMap(\.observed).min().map { "가장 오래된 관측 \(time($0))" } ?? "관측 기록 없음")
        } else {
            for remote in remotes {
                if remote.health == .ok, let observed = remote.observed { parts.append("\(remote.name) \(time(observed))") }
                else { parts.append("\(remote.name) \(remote.health.title)" + (remote.observed.map { " (지난 관측 \(time($0)))" } ?? "")) }
            }
        }
        return parts.joined(separator: " · ")
    }
    private static func time(_ date: Date) -> String { date.formatted(date: .omitted, time: .standard) }
}

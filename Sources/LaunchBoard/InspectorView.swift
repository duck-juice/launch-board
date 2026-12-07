import SwiftUI
import AppKit
import LaunchBoardCore

struct InspectorView: View {
    @ObservedObject var model: BoardModel
    @ObservedObject var ui: BoardUIState

    var body: some View {
        if let server = model.inspectedServerRef {
            ServerInfoView(model: model, server: server)
        } else if model.selectedIDs.count > 1 {
            multipleSelection
        } else if let row = model.selectedRow {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .top) {
                    Image(systemName: row.service.scheduled ? "clock" : "server.rack").font(.title2).foregroundStyle(.tint).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(row.name).font(.title3.bold()).lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                        // The server is always named next to the service so a remote row is never mistaken for a local one.
                        Label(row.server.isLocal ? "\(row.server.name) · \(row.service.domain)" : "\(row.server.name) · \(row.server.host ?? "") · \(row.service.domain)",
                              systemImage: row.server.isLocal ? "desktopcomputer" : "network")
                            .font(.callout).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle)
                    }
                    Spacer(minLength: 0)
                    Menu {
                        Button(model.mineMenuTitle(for: [row])) { model.setMine([row], !model.isMine(row)) }
                        Divider()
                        if model.collections.groups.isEmpty { Text("사이드바에서 그룹을 추가하세요") }
                        ForEach(model.collections.groups) { group in
                            Toggle(group.name, isOn: Binding(get: { model.inGroup(row, group) }, set: { _ in model.toggleGroup(row, group: group) }))
                        }
                    } label: { Label("서비스 분류", systemImage: "folder.badge.plus").labelStyle(.iconOnly) }
                    .menuStyle(.borderlessButton).fixedSize().help("내 서비스 지정과 그룹 분류")
                    let favorite = model.isFavorite(row)
                    Button { model.toggleFavorite(row) } label: {
                        Label(favorite ? "즐겨찾기에서 제거" : "즐겨찾기에 추가", systemImage: favorite ? "star.fill" : "star").labelStyle(.iconOnly)
                    }
                    .buttonStyle(.borderless).help(favorite ? "즐겨찾기에서 제거" : "즐겨찾기에 추가")
                }
                // The first thing under the name: whether this service is one of the person's own (D-0024). The list's right-click menu does the same.
                Toggle(isOn: Binding(get: { model.isMine(row) }, set: { model.setMine([row], $0) })) { Text("내 서비스") }
                    .toggleStyle(.checkbox)
                    .help(model.isMine(row) ? "내 서비스 목록에서 뺍니다" : "내 서비스 목록에 넣습니다")
                    .accessibilityLabel("내 서비스")
                    .accessibilityValue(model.isMine(row) ? "표시됨" : "표시 안 됨")
                if !row.server.isLocal {
                    Banner(text: "원격 · 읽기 전용. 제어, 로그, 정의 파일은 이 화면에서 제공하지 않습니다.", kind: .info)
                }
                if !row.current { Banner(text: Self.lastObservationBanner(at: row.observedAt), kind: .warning) }
                if row.service.state == .failed { Banner(text: "\(row.service.stateSummary).\(row.server.isLocal ? " 로그를 확인하세요." : "")", kind: .warning) }
                if row.server.isLocal {
                    HStack {
                        ForEach(ServiceAction.allCases, id: \.self) { action in
                            Button(action.rawValue) { ui.request(action, row) }
                                .disabled(!ServiceCommand.enabled(action, row, model: model))
                                .help(ServiceCommand.blockReason(action, row, model: model) ?? "\(action.rawValue) 전에 확인합니다.")
                        }
                    }
                }
                if let reason = model.controlBlockReason(row), row.server.isLocal { Text(reason).font(.callout).foregroundStyle(.secondary) }
                if let notice = model.notice, model.noticeTarget == row.id { Text(notice).font(.callout).textSelection(.enabled) }
                Picker("상세", selection: $ui.tab) { ForEach(InspectorTab.allCases, id: \.self) { Text($0.rawValue).tag($0) } }
                    .pickerStyle(.segmented).labelsHidden()
                switch ui.tab {
                case .overview: overview(row)
                case .load: ScrollView { MetricsChartView(model: model, row: row).padding(.top, 4) }
                case .logs: logs(row)
                case .history: history(row)
                }
                Spacer(minLength: 0)
            }
            .padding(16)
        } else {
            ContentUnavailableView("서비스 선택", systemImage: "sidebar.right", description: Text("목록에서 서비스를 선택하세요. 사이드바의 서버를 선택하면 서버 정보가 보입니다."))
        }
    }

    /// The banner of a row from a last observation: when, and what that means (the same sentence as the glossary and the status-bar tooltip).
    static func lastObservationBanner(at observedAt: Date?) -> String {
        "지난 관측 \(observedAt.map { $0.formatted(date: .omitted, time: .standard) } ?? "—") · 현재 상태가 아닐 수 있습니다. " + ObservationHelp.lastObservationMeaning + "."
    }

    /// Several rows are selected: the inspector has no single service to describe, so it says how many and marks them together.
    var multipleSelection: some View {
        let rows = model.selectedRows
        return VStack(alignment: .leading, spacing: 14) {
            Label("서비스 \(rows.count)개 선택", systemImage: "square.stack.3d.up").font(.title3.bold())
                .accessibilityAddTraits(.isHeader)
            Text("선택한 서비스를 한 번에 내 서비스에 넣거나 뺍니다. 서비스를 시작·중지하지는 않습니다.").font(.callout).foregroundStyle(.secondary)
            Button(model.mineMenuTitle(for: rows)) { model.setMine(rows, !model.allMine(rows)) }
                .disabled(rows.isEmpty)
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(rows) { row in
                        HStack(spacing: 6) {
                            Image(systemName: model.isMine(row) ? "checkmark.circle.fill" : "circle").foregroundStyle(model.isMine(row) ? Color.accentColor : Color.secondary).accessibilityHidden(true)
                            Text(row.name).lineLimit(1).truncationMode(.middle)
                            Spacer(minLength: 0)
                            Text(row.server.name).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel("\(row.name), \(row.server.name), " + (model.isMine(row) ? "내 서비스" : "내 서비스 아님"))
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(16)
    }

    func overview(_ row: BoardRow) -> some View {
        let item = row.service
        return ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                // The first line of a row under ‘주의 필요’: why it is there, in the selector's own words (persona round 1, item 2).
                if let reason = row.attentionReason {
                    Label("주의 사유: \(reason)", systemImage: "exclamationmark.triangle.fill").symbolRenderingMode(.multicolor)
                        .font(.callout).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                        .accessibilityLabel("주의 사유 \(reason)")
                    Divider()
                }
                ExplainSection(row: row); Divider()
                LabeledContent("서버", value: row.server.isLocal ? row.server.name : "\(row.server.name) (\(row.server.host ?? "—"))"); Divider()
                LabeledContent("출처") {
                    HStack(spacing: 6) {
                        OriginBadge(provenance: row.provenance)
                        Menu { OriginMenuItems(model: model, row: row) } label: { Text("변경") }
                            .menuStyle(.borderlessButton).fixedSize().help("출처를 직접 지정하거나 자동 판정으로 되돌립니다")
                    }
                }
                Text((row.provenance.manual ? "" : "근거: ") + row.provenance.evidence).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                Divider()
                LabeledContent("실행 상태") { StateBadge(state: item.state) }.help(ObservationHelp.runState); Divider()
                LabeledContent("건강 상태", value: "미확인").help(ObservationHelp.healthState); Divider()
                LabeledContent("PID", value: item.runtime?.pid.map(String.init) ?? "—"); Divider()
                LabeledContent("수신 포트 (TCP)") { Text(row.tcpPortsDetail).textSelection(.enabled).multilineTextAlignment(.trailing) }
                Text("대표 PID의 LISTEN 소켓 관측입니다. 자식 프로세스·UDP는 제외하며 외부 접속 가능 여부나 건강 상태를 뜻하지 않습니다.").font(.caption).foregroundStyle(.secondary)
                Divider()
                LabeledContent("최근 종료", value: item.runtime.map { $0.termination.summary } ?? "—"); Divider()
                LabeledContent("실행 조건", value: item.scheduled ? "예약 작업" : "정의에 따름"); Divider()
                metrics(row)
                Text("건강 상태는 아직 확인하지 않습니다. 프로세스 실행 여부만으로 HTTP 응답이나 업무 성공을 정상으로 추정하지 않습니다.").font(.caption).foregroundStyle(.secondary).padding(.top, 6)
                let issues = model.issues(for: row)
                if !issues.isEmpty {
                    Text("정의 경고").font(.headline).padding(.top, 6)
                    ForEach(issues) { issue in
                        Label(issue.message, systemImage: "exclamationmark.triangle.fill").labelStyle(.titleAndIcon).symbolRenderingMode(.multicolor)
                    }
                }
                Text("Label").font(.headline).padding(.top, 6)
                Text(item.label).font(.callout.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                // Paths and Finder exist only for this Mac's own definitions; remote snapshots never carry them.
                if row.server.isLocal, let path = item.path {
                    Text("정의 파일").font(.headline).padding(.top, 6)
                    Text(path).font(.callout.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                    Button("Finder에서 보기") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
                }
            }
            .font(.callout).labeledContentStyle(BoardValueStyle()).padding(.top, 4)
        }
    }

    @ViewBuilder func metrics(_ row: BoardRow) -> some View {
        if let metrics = row.metrics {
            LabeledContent("CPU (구간)", value: MetricFormat.cpu(metrics.cpuPercent) + (MetricFormat.wholeSeconds(metrics.intervalSeconds).map { " · \($0)초" } ?? ""))
            LabeledContent("CPU 1분 평균", value: MetricFormat.cpu(metrics.cpuAverage1m) + " · 최대 " + MetricFormat.cpu(metrics.cpuMax1m))
            LabeledContent("메모리 (RSS)", value: MetricFormat.memory(bytes: metrics.rssBytes.map { Double($0) }))
            LabeledContent("표본 시각", value: metrics.sampledAt.formatted(date: .omitted, time: .standard))
            Text("코어 1개 = 100%. 최근 60초 중 \(MetricFormat.wholeSeconds(metrics.cpuCoverage1mSeconds) ?? 0)초를 측정했습니다. 주 PID만 측정하며 자식 프로세스는 합산하지 않습니다.").font(.caption).foregroundStyle(.secondary)
        } else if row.server.isLocal, model.mode == .localOnly {
            // The legacy ps value is a decaying average, so it is named as such and never shown as interval CPU.
            LabeledContent("CPU (ps 감쇠 평균)", value: row.service.cpu.map { String(format: "%.1f%%", $0) } ?? "—")
            LabeledContent("메모리 (RSS)", value: row.service.memoryMB.map { String(format: "%.1f MB", $0) } ?? "—")
            Text("수집기를 사용하지 않아 구간 CPU와 부하 이력이 없습니다. ps 값은 최대 약 1분의 감쇠 평균입니다. 현재 프로세스만 측정하며 자식 프로세스는 합산하지 않습니다.").font(.caption).foregroundStyle(.secondary)
        } else {
            LabeledContent("CPU", value: "—")
            LabeledContent("메모리", value: "—")
            Text(row.service.runtime?.pid == nil ? "실행 중이 아니어서 측정값이 없습니다." : "수집기 표본이 없습니다. 연결 상태를 확인하세요.").font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder func logs(_ row: BoardRow) -> some View {
        if !row.server.isLocal {
            // Remote logs are out of scope for this version; nothing is fetched from the remote Mac.
            ContentUnavailableView("원격 로그는 제공하지 않습니다", systemImage: "doc.text.magnifyingglass",
                                   description: Text("원격 Mac의 로그와 환경 정보는 공유하지 않습니다. 필요하면 해당 Mac에서 직접 확인하세요."))
        } else {
            let item = row.service
            VStack(alignment: .leading, spacing: 10) {
                if item.logs.isEmpty {
                    Text("정의에 stdout/stderr 로그 경로가 없습니다.").font(.callout).foregroundStyle(.secondary)
                } else {
                    Picker("로그 파일", selection: $model.logPath) {
                        Text("파일 선택").tag("")
                        ForEach(Array(Set(item.logs)).sorted(), id: \.self) { path in Text(URL(fileURLWithPath: path).lastPathComponent).tag(path) }
                    }
                    HStack {
                        Button(model.logBusy ? "읽는 중…" : "읽기") { model.readLog() }.disabled(model.logPath.isEmpty || model.logBusy)
                        Text("마지막 64KB · 수동 갱신").font(.caption).foregroundStyle(.secondary)
                    }
                    ScrollView([.vertical, .horizontal]) {
                        Text(model.log).font(.system(size: 11, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .topLeading).padding(10)
                    }
                    .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                }
            }
        }
    }

    func history(_ row: BoardRow) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Text(row.server.isLocal ? "관측 시작 이후의 현재 세션 이력입니다." : "원격 서비스의 상태 이력은 아직 기록하지 않습니다. 서버 연결 변화는 하단 최근 이벤트에 표시합니다.")
                    .font(.caption).foregroundStyle(.secondary)
                let events = model.events(for: row)
                if events.isEmpty && row.server.isLocal { Text("이 서비스의 이력이 아직 없습니다.").font(.callout).foregroundStyle(.secondary) }
                ForEach(events) { event in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Image(systemName: event.outcome.isProblem ? "exclamationmark.triangle.fill" : "circle").foregroundStyle(event.outcome.isProblem ? Color.orange : Color.secondary).accessibilityHidden(true)
                            Text(event.outcome.rawValue).font(.caption).foregroundStyle(.secondary)
                            Text(event.date.formatted(date: .omitted, time: .standard)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        }
                        Text(event.text).font(.callout).textSelection(.enabled)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

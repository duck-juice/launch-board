import SwiftUI
import AppKit
import LaunchBoardCore

/// The two tabs at the top of the inspector panel: what is selected, and the conversation with Apple Intelligence about it (D-0024).
enum InspectorPane: String, CaseIterable { case info = "정보", chat = "대화" }

/// Window-level UI state shared between the board window and menu commands.
/// Commands read it through `@FocusedObject`, so they are disabled while the board window is not focused.
@MainActor
final class BoardUIState: ObservableObject {
    private let defaults: UserDefaults
    /// The conversation lives as long as this state, not as long as the tab it is drawn in: switching to the information tab, folding
    /// the panel or closing the board window does not forget it.
    let chat: ChatController
    @Published var inspectorShown: Bool { didSet { defaults.set(inspectorShown, forKey: "inspectorShown") } }
    /// The tab of the inspector panel, remembered like the panel itself.
    @Published var inspectorPane: InspectorPane { didSet { defaults.set(inspectorPane.rawValue, forKey: "inspectorPane") } }
    /// The left sidebar, shown or hidden (⌘B). The window's split view reads and writes it, so dragging the sidebar shut is the same state.
    @Published var sidebarVisibility: NavigationSplitViewVisibility = .all
    @Published var searchPresented = false
    /// The toolbar's server-scope popover (⌃⌘S and View ▸ 서버 범위…), so the menu can open what the toolbar button opens (persona round 1, item 3).
    @Published var scopePickerShown = false
    /// Parent lines of the grouped table that are open, by parent ID. For this session only; they all start folded.
    @Published var expandedParents: Set<String> = []
    @Published var tab = InspectorTab.overview
    @Published var pending: ControlRequest?
    @Published var issuesShown = false
    /// The sheet that helps choose "내 서비스" (D-0025), opened from the empty list, the sidebar's "내 서비스" row and the "내 서비스" menu.
    @Published var setupShown = false
    @Published var trustTarget: TrustTarget?
    /// Tab to open once the selection lands on this service ID; consumed by the selection-change handler,
    /// which otherwise resets the inspector to the overview.
    private var tabOnSelect: (id: String, tab: InspectorTab)?
    init(defaults: UserDefaults = .standard, chat: ChatController = .shared) {
        self.defaults = defaults
        self.chat = chat
        inspectorShown = defaults.object(forKey: "inspectorShown") as? Bool ?? false
        inspectorPane = defaults.string(forKey: "inspectorPane").flatMap(InspectorPane.init(rawValue:)) ?? .info
    }
    func request(_ action: ServiceAction, _ row: BoardRow) { pending = ControlRequest(action: action, row: row) }

    /// ✨, ⇧⌘A, the View menu and the menu bar item: the panel opens on the conversation tab; already open, only the tab changes.
    /// Asking again never closes it (⌘L and ⌥⌘I fold the panel).
    func showChat() {
        inspectorShown = true
        inspectorPane = .chat
    }
    /// ⌘L and ⌥⌘I fold or unfold the panel and leave its tab as it was.
    func toggleInspector() { inspectorShown.toggle() }
    func toggleScopePicker() { scopePickerShown.toggle() }
    var sidebarHidden: Bool { sidebarVisibility == .detailOnly }
    func toggleSidebar() { sidebarVisibility = sidebarHidden ? .all : .detailOnly }

    /// ⌘I: the information of the server the person is looking at: the one in the scope, else the server of the selected service, else this Mac.
    func showServerInfo(model: BoardModel) {
        let target: UUID
        if case let .server(id) = model.scope { target = id }
        else if let row = model.selectedRow { target = row.server.descriptorID }
        else { target = BoardModel.localDescriptorID }
        model.inspectServer(target)
        inspectorShown = true
        inspectorPane = .info
    }
    /// A server row of the sidebar (right-click ▸ 정보): selects that server and shows its information.
    func showServerInfo(_ id: UUID, model: BoardModel) {
        model.selectServer(.server(id))
        model.inspectServer(id)
        inspectorShown = true
        inspectorPane = .info
    }
    /// A new search term: every parent that holds a match is opened, including one the person folded under the previous term. Emptying the
    /// search does not fold anything again.
    func searchQueryChanged(_ query: String, parentIDs: Set<String>) {
        guard !query.isEmpty else { return }
        let opened = expandedParents.union(parentIDs)
        if opened != expandedParents { expandedParents = opened }
    }
    /// The parents of the table changed while a search is typed (a refresh brought a match, or one went away): only a parent that appeared is
    /// opened. One the person folded stays folded, and a refresh that merely reorders the same parents opens nothing.
    func openNewParents(query: String, previous: Set<String>, current: Set<String>) {
        guard !query.isEmpty else { return }
        let fresh = current.subtracting(previous)
        if !fresh.isEmpty { expandedParents.formUnion(fresh) }
    }
    /// Opens the log tab for `row`, selecting it first when the command targets another row (context menu).
    func showLogs(_ row: BoardRow, model: BoardModel) {
        inspectorShown = true
        inspectorPane = .info
        if model.selection == row.id { tab = .logs; tabOnSelect = nil; model.inspectServer(nil) }
        else { tabOnSelect = (row.id, .logs); model.userSelect([row.id]) }
    }
    /// Tab for a newly selected row: the requested one if a command asked for it, else the overview.
    func tab(afterSelecting id: String?) -> InspectorTab {
        defer { tabOnSelect = nil }
        if let request = tabOnSelect, request.id == id { return request.tab }
        return .overview
    }
}

enum InspectorTab: String, CaseIterable { case overview = "개요", load = "부하", logs = "로그", history = "이력" }

/// Every keyboard shortcut of the board, in one place so the menus, the help window and the tests read the same table. A key is bound to one
/// command only. ⌥⌘I is kept as the macOS-conventional inspector shortcut next to ⌘L.
/// ⌃⌘S opens the server scope: S for 서버, with ⌃ because ⌘S and ⇧⌘S are Save/Duplicate everywhere on macOS and ⌘E is Use Selection for Find.
enum AppShortcut: CaseIterable {
    case search, refresh, sidebar, inspector, inspectorAlternate, serverInfo, serverScope, chat, grouping, settings

    var key: KeyEquivalent {
        switch self {
        case .search: "f"
        case .refresh: "r"
        case .sidebar: "b"
        case .inspector: "l"
        case .inspectorAlternate, .serverInfo: "i"
        case .serverScope: "s"
        case .chat: "a"
        case .grouping: "g"
        case .settings: ","
        }
    }
    var modifiers: EventModifiers {
        switch self {
        case .inspectorAlternate: [.command, .option]
        case .serverScope: [.command, .control]
        case .chat, .grouping: [.command, .shift]
        default: .command
        }
    }
    /// The help window's line for it.
    var title: String {
        switch self {
        case .search: "서비스 검색"
        case .refresh: "새로고침"
        case .sidebar: "사이드바 보기/가리기"
        case .inspector: "인스펙터 보기/가리기"
        case .inspectorAlternate: "인스펙터 보기/가리기 (다른 단축키)"
        case .serverInfo: "서버 정보 (인스펙터)"
        case .serverScope: "서버 범위 선택 (↑↓로 고르고 Return, Esc로 닫기)"
        case .chat: "Apple Intelligence 대화 (인스펙터의 대화 탭)"
        case .grouping: "앱·그룹으로 묶어 보기"
        case .settings: "설정"
        }
    }
    var display: String {
        (modifiers.contains(.control) ? "⌃" : "") + (modifiers.contains(.option) ? "⌥" : "") + (modifiers.contains(.shift) ? "⇧" : "")
            + (modifiers.contains(.command) ? "⌘" : "") + String(key.character).uppercased()
    }
}

struct ControlRequest: Identifiable {
    let action: ServiceAction
    let row: BoardRow
    var item: Service { row.service }
    var id: String { row.id + "#" + action.rawValue }
    var title: String { "‘\(item.name)’ 서비스를 \(action.rawValue)할까요?" }
    var message: String {
        switch action {
        case .start: "선택한 서비스에만 시작 명령을 보냅니다. 현재 세션에 등록되지 않았다면 정의 파일로 등록한 뒤 실행합니다."
        case .restart: "실행 중인 프로세스를 종료하고 다시 실행합니다. 진행 중인 작업이 중단될 수 있습니다."
        case .stop: "현재 세션에서 서비스를 등록 해제하고 중지합니다. 정의 파일과 로그인 시 실행 정책은 유지됩니다."
        }
    }
}

/// One source of truth for service command availability, used by the inspector buttons,
/// the Services menu and the table context menu.
@MainActor
enum ServiceCommand {
    static func blockReason(_ action: ServiceAction, _ row: BoardRow, model: BoardModel) -> String? {
        if let reason = model.controlBlockReason(row) { return reason }
        let item = row.service
        if action == .start, item.state == .running { return "이미 실행 중입니다." }
        if action != .start, item.runtime == nil { return "현재 세션에 등록되지 않은 서비스입니다." }
        return nil
    }
    static func enabled(_ action: ServiceAction, _ row: BoardRow, model: BoardModel) -> Bool {
        blockReason(action, row, model: model) == nil
    }
}

/// Shared menu items for the Services menu and the table context menu.
struct ServiceMenuItems: View {
    @ObservedObject var model: BoardModel
    let ui: BoardUIState?
    /// The one row the item-specific commands act on; nil when several rows are chosen, which leaves only the commands that work on many.
    let row: BoardRow?
    /// Every row the menu was opened for (a selection of several). Only "내 서비스에 추가/제거" acts on all of them.
    var rows: [BoardRow]?
    @ObservedObject private var explain = ExplainController.shared
    /// Local rows only: remote rows never reach a path, Finder or log action.
    private var local: BoardRow? { row?.server.isLocal == true ? row : nil }
    private var targets: [BoardRow] { rows ?? row.map { [$0] } ?? [] }
    var body: some View {
        Button("상세 보기") { if let row { model.userSelect([row.id]); ui?.inspectorShown = true; ui?.inspectorPane = .info } }
            .disabled(ui == nil || row == nil)
        Button("이 서비스 설명") { if let row, let ui { ExplainMenuAction.perform(row, model: model, ui: ui, explain: explain) } }
            .disabled(!ExplainMenuAction.isEnabled(row, ui: ui, explain: explain))
        ForEach(ServiceAction.allCases, id: \.self) { action in
            Button("\(action.rawValue)…") { if let row { ui?.request(action, row) } }
                .disabled(ui == nil || row.map { !ServiceCommand.enabled(action, $0, model: model) } ?? true)
        }
        Divider()
        Button(model.mineMenuTitle(for: targets)) { model.setMine(targets, !model.allMine(targets)) }
            .disabled(ui == nil || targets.isEmpty)
        Menu("출처 지정") { OriginMenuItems(model: model, row: row) }
            .disabled(ui == nil || row == nil)
        // Groups and favorites act on every chosen row, like "내 서비스": a parent line stands for all of its children (persona round 1, item 4).
        Menu(targets.count > 1 ? "그룹에 넣기 (\(targets.count)개)" : "그룹에 넣기") {
            if model.collections.groups.isEmpty { Text("사이드바에서 그룹을 추가하세요") }
            ForEach(model.collections.groups) { group in
                Toggle(group.name, isOn: Binding(get: { model.allInGroup(targets, group) }, set: { model.setGroup(targets, group, $0) }))
            }
        }.disabled(ui == nil || targets.isEmpty)
        if let row, !row.server.isLocal, case let .loaded(snapshot)? = model.remoteGroupFeeds[row.server.descriptorID] {
            Menu("\(row.server.name) 서버 그룹") {
                if snapshot.groups.isEmpty { Text("서버 그룹 없음") }
                ForEach(snapshot.groups) { group in
                    Toggle(group.name, isOn: Binding(get: { group.serviceIDs.contains(row.service.id) }, set: { included in
                        model.editRemoteGroup(row.server.descriptorID, .membership(id: group.id, serviceID: row.service.id, included: included))
                    }))
                }
            }.disabled(ui == nil || !model.canEditRemoteGroups(row.server.descriptorID))
        }
        Button(model.favoriteMenuTitle(for: targets)) { model.setFavorite(targets, !model.allFavorite(targets)) }
            .disabled(ui == nil || targets.isEmpty)
        Button("Finder에서 보기") { if let path = local?.service.path { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) } }
            .disabled(ui == nil || local?.service.path == nil)
        Button("로그 보기") { if let local { ui?.showLogs(local, model: model) } }
            .disabled(ui == nil || local == nil)
    }
}

struct StateBadge: View {
    let state: RunState
    // Lookup tables instead of an exhaustive switch so a new RunState still renders neutrally.
    private static let symbols: [RunState: String] = [.running: "circle.fill", .failed: "exclamationmark.triangle.fill", .scheduled: "clock", .waiting: "clock", .stopped: "stop.circle", .unknown: "questionmark.circle"]
    private static let colors: [RunState: Color] = [.running: .green, .failed: .orange]
    var body: some View {
        // Color only on the icon; text stays primary for contrast in light mode.
        Label {
            Text(state.rawValue).foregroundStyle(.primary)
        } icon: {
            Image(systemName: Self.symbols[state] ?? "questionmark.circle").foregroundStyle(Self.colors[state] ?? .secondary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("실행 상태 \(state.rawValue)")
    }
}

/// State cell of a parent line (D-0026): "실행 2/3 · 주의 1", or "미확인 1/3" / "지난 관측 3/3" when a child's state is not known or not current.
/// The icon follows the same decision as the text, so it never shows green for a line the text calls uncertain.
struct GroupSummaryBadge: View {
    let summary: GroupSummary
    let current: Bool
    private var symbol: (name: String, color: Color) {
        switch summary.status {
        case .unknown: ("questionmark.circle", .secondary)
        case .stale: ("clock.badge.exclamationmark", .orange)
        case .stopped: ("stop.circle", .secondary)
        case let .running(count):
            if summary.attention > 0 { ("exclamationmark.triangle.fill", .orange) }
            else if count == summary.total { ("circle.fill", .green) }
            else if count == 0 { ("circle", .secondary) }
            else { ("circle.lefthalf.filled", .green) }
        }
    }
    var body: some View {
        // Color only on the icon, like StateBadge; the text stays primary for contrast in light mode.
        Label {
            Text(summary.badge).foregroundStyle(.primary).lineLimit(1)
        } icon: {
            Image(systemName: symbol.name).foregroundStyle(symbol.color)
        }
        .opacity(current ? 1 : 0.6)
        .help("묶음 \(summary.total)개의 상태입니다. 하나라도 미확인이거나 지난 관측이면 그 상태를 그대로 보이며, 실행 중이라고 합산하지 않습니다.")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("묶음 상태 \(summary.badge)")
    }
}

extension Service {
    /// Sort key for the state column: attention first, then unknown, then the rest.
    var stateRank: Int { [RunState.failed: 0, .unknown: 1, .running: 2, .scheduled: 3, .waiting: 4, .stopped: 5][state] ?? 1 }
    var pidSortKey: Int { runtime?.pid ?? .max }
}

/// Source cell: category icon and short name (the app's name for installed services), with Homebrew and manual marks.
struct OriginBadge: View {
    let provenance: ServiceProvenance
    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: provenance.kind.symbol).foregroundStyle(.secondary).accessibilityHidden(true)
            Text(provenance.shortTitle).lineLimit(1).truncationMode(.tail).layoutPriority(1)
            if provenance.homebrew {
                Text("Homebrew").font(.caption2).foregroundStyle(.secondary).lineLimit(1).fixedSize()
                    .padding(.horizontal, 4).padding(.vertical, 1)
                    .overlay(Capsule().strokeBorder(.secondary.opacity(0.5)))
            }
            if provenance.manual { Image(systemName: "hand.point.up.left").font(.caption).foregroundStyle(.secondary).accessibilityHidden(true) }
        }
        .help(provenance.evidence)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(provenance.accessibilityText)
    }
}

/// Source override items shared by the inspector and the context menus. The checkmark follows the shown category;
/// choosing the checked manual category again returns it to automatic, and the checked automatic category stays as is.
struct OriginMenuItems: View {
    @ObservedObject var model: BoardModel
    let row: BoardRow?
    var body: some View {
        ForEach(ServiceSourceKind.allCases, id: \.self) { kind in
            Toggle(kind.title, isOn: Binding(get: { row?.provenance.kind == kind }, set: { checked in if let row { model.toggleOrigin(row, kind, checked: checked) } }))
        }
        Divider()
        Button("자동 판정으로 되돌리기") { if let row { model.setOrigin(row, nil) } }
            .disabled(row?.provenance.manual != true)
    }
}

struct BoardValueStyle: LabeledContentStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(alignment: .firstTextBaseline) { configuration.label.foregroundStyle(.secondary); Spacer(minLength: 12); configuration.content }
    }
}

struct Banner: View {
    enum Kind { case error, warning, info }
    let text: String
    let kind: Kind
    var action: (title: String, run: () -> Void)?
    var secondary: (title: String, run: () -> Void)?
    // Error = the latest observation failed; warning = observation succeeded with problems.
    private var symbol: String { switch kind { case .error: "xmark.octagon.fill"; case .warning: "exclamationmark.triangle.fill"; case .info: "info.circle" } }
    private var tint: Color { switch kind { case .error: .red; case .warning: .orange; case .info: .secondary } }
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: symbol).foregroundStyle(tint).accessibilityHidden(true)
            Text(text).foregroundStyle(.primary).frame(maxWidth: .infinity, alignment: .leading)
            if let secondary { Button(secondary.title, action: secondary.run).controlSize(.small) }
            if let action { Button(action.title, action: action.run).controlSize(.small) }
        }
        .font(.callout)
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(tint.opacity(kind == .error ? 0.14 : 0.1))
        .accessibilityElement(children: .combine)
    }
}

/// Definition problems behind the warning banner. Shows only kind, path and service ID, never plist contents.
struct IssuesSheet: View {
    @ObservedObject var model: BoardModel
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("정의 확인 · 경고 \(model.issues.filter(\.isWarning).count)개 · 안내 \(model.issues.filter { !$0.isWarning }.count)개").font(.title3.bold())
            Text("정의 파일 확인 결과입니다. 서비스 실행 실패와는 별개이며 파일을 자동 수정하거나 삭제하지 않습니다.").foregroundStyle(.secondary)
            List(model.issues) { issue in
                VStack(alignment: .leading, spacing: 4) {
                    Label(issue.kind.rawValue, systemImage: issue.isWarning ? "exclamationmark.triangle.fill" : "info.circle").labelStyle(IssueLabelStyle(warning: issue.isWarning)).font(.headline)
                    Text(issue.message).foregroundStyle(.secondary)
                    if let id = issue.serviceID { Text(id).font(.callout.monospaced()).textSelection(.enabled) }
                    Text(issue.path).font(.callout.monospaced()).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                }
                .padding(.vertical, 4)
                .accessibilityElement(children: .combine)
            }
            .frame(minHeight: 200)
            HStack { Spacer(); Button("닫기") { dismiss() }.keyboardShortcut(.defaultAction) }
        }
        .padding(20)
        .frame(minWidth: 460, idealWidth: 540, minHeight: 320)
    }
}

private struct IssueLabelStyle: LabelStyle {
    var warning = true
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 6) { configuration.icon.foregroundStyle(warning ? Color.orange : Color.secondary).accessibilityHidden(true); configuration.title }
    }
}

/// The "묶어 보기" button and menu item. They work in the table; in the lists that fold their groups themselves ("내 서비스", a group) they are
/// off, and say why in the tooltip and as the accessibility value.
enum GroupingControl {
    static let managedListNote = "이 화면은 그룹별로 이미 접혀 있습니다"
    static func value(available: Bool, on: Bool) -> String { available ? (on ? "켜짐" : "꺼짐") : managedListNote }
    static func help(available: Bool) -> String {
        let base = "앱·그룹으로 묶어 보기 (\(AppShortcut.grouping.display))"
        return available ? base + " · 전체 서비스·출처 같은 목록에서 한 앱이 올린 서비스와 내 그룹을 한 줄 아래로 접습니다"
            : managedListNote + " · " + base + "는 전체 서비스·출처 같은 표에서 씁니다"
    }
}

/// Keyboard walk of the server-scope popover: ↑↓ move the choice and stop at the ends; other directions do nothing.
enum ScopePickerKeys {
    static func moved(_ index: Int, by direction: MoveCommandDirection, count: Int) -> Int {
        guard count > 0 else { return 0 }
        let current = min(max(index, 0), count - 1)
        switch direction {
        case .down: return min(current + 1, count - 1)
        case .up: return max(current - 1, 0)
        default: return current
        }
    }
    /// What a key does while the popover is open: nil leaves the event to the app. A key with a modifier (⌘↑, ⌥↓, ⌃Return) is some other
    /// command and is left alone (arrow keys carry `.numericPad`/`.function` themselves, which do not count). Space in a text field (the search
    /// field) stays a space; Return still closes.
    /// `composing`: an input method holds marked text (한글 조합 중): Return and the arrows belong to the composition; only Esc still closes.
    enum Action: Equatable { case move(MoveCommandDirection), close }
    static func action(forKeyCode code: UInt16, modifiers: NSEvent.ModifierFlags = [], textIsFirstResponder: Bool = false, composing: Bool = false) -> Action? {
        guard modifiers.intersection(.deviceIndependentFlagsMask).subtracting([.numericPad, .function]).isEmpty else { return nil }
        if composing { return code == 53 ? .close : nil }
        switch code {
        case 125: return .move(.down)
        case 126: return .move(.up)
        case 49: return textIsFirstResponder ? nil : .close   // Space
        case 36, 76, 53: return .close   // Return, keypad Enter, Esc
        default: return nil
        }
    }
}

/// A local key-down monitor that lives while the server-scope popover is open (`BoardView.scopeList`). The popover's window is never the key
/// window, so without it the arrow keys would walk the sidebar behind the popover instead. It takes only events of the board window and its
/// child windows (the popover), passes everything while the popover is not shown, and is released by `stop()` — called when the popover
/// closes, when the board window closes and when the app resigns active — or by `deinit`, whichever comes first; a second `stop()` is a no-op.
@MainActor
final class ScopePickerKeyMonitor {
    nonisolated(unsafe) private var token: Any?
    nonisolated(unsafe) private var observers: [NSObjectProtocol] = []
    private let center: NotificationCenter
    private let isShown: () -> Bool
    private let choices: () -> [ServerScope]
    private let current: () -> ServerScope
    private let choose: (ServerScope) -> Void
    private let close: () -> Void
    private let acceptsWindow: (NSWindow?) -> Bool
    private(set) var isInstalled = false

    /// `board`: the board window whose events (and whose popover's events) are handled; `accepts` overrides that check (tests). With neither, no
    /// event is accepted.
    init(isShown: @escaping () -> Bool, choices: @escaping () -> [ServerScope], current: @escaping () -> ServerScope,
         choose: @escaping (ServerScope) -> Void, close: @escaping () -> Void, accepts: ((NSWindow?) -> Bool)? = nil, board: NSWindow?,
         center: NotificationCenter = .default) {
        self.isShown = isShown; self.choices = choices; self.current = current; self.choose = choose; self.close = close; self.center = center
        weak var boardWindow = board
        acceptsWindow = accepts ?? { window in
            guard let boardWindow, let window else { return false }
            return window === boardWindow || window.parent === boardWindow
        }
        token = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            // The monitor is called on the main thread (AppKit); NSEvent is not Sendable, so only a Bool crosses the isolation check.
            nonisolated(unsafe) let event = event
            let taken = MainActor.assumeIsolated { self.map { $0.handle(event) == nil } ?? false }
            return taken ? nil : event
        }
        isInstalled = true
        observers.append(center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.stop() }
        })
        if let board {
            observers.append(center.addObserver(forName: NSWindow.willCloseNotification, object: board, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.stop() }
            })
        }
    }

    func accepts(_ window: NSWindow?) -> Bool { acceptsWindow(window) }

    /// The monitor's decision for one key-down: nil when the key was taken, the event when it passes to the app.
    func handle(_ event: NSEvent) -> NSEvent? {
        guard isInstalled, isShown(), acceptsWindow(event.window) || event.windowNumber == 0 && acceptsWindow(nil) else { return event }
        let text = event.window?.firstResponder as? NSTextView
        let action = ScopePickerKeys.action(forKeyCode: event.keyCode, modifiers: event.modifierFlags, textIsFirstResponder: text != nil, composing: text?.hasMarkedText() ?? false)
        guard let action else { return event }
        switch action {
        case let .move(direction):
            let scopes = choices()
            let index = scopes.firstIndex(of: current()) ?? 0
            let next = ScopePickerKeys.moved(index, by: direction, count: scopes.count)
            if scopes.indices.contains(next), next != index { choose(scopes[next]) }
        case .close: close()
        }
        return nil
    }

    /// Removes the monitor and the observers. Safe to call more than once; `deinit` does the same for an instance released without it.
    func stop() {
        guard isInstalled else { return }
        isInstalled = false
        Self.release(token: &token, observers: &observers, from: center)
    }

    private nonisolated static func release(token: inout Any?, observers: inout [NSObjectProtocol], from center: NotificationCenter) {
        if let current = token { NSEvent.removeMonitor(current); token = nil }
        for observer in observers { center.removeObserver(observer) }
        observers = []
    }

    deinit { Self.release(token: &token, observers: &observers, from: center) }
}
